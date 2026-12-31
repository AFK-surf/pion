/* pion_prof.c — Native built-in profiler runtime for Pion.
 * Compiled into libpionrt_prof.a with -DPION_PROF=1 -fno-omit-frame-pointer.
 * Never linked into regular libpionrt.a (zero bytes in normal builds). */

#ifndef _WIN32
#if defined(__linux__)
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#elif defined(__APPLE__)
#ifndef _DARWIN_C_SOURCE
#define _DARWIN_C_SOURCE
#endif
#else
#ifndef _POSIX_C_SOURCE
#define _POSIX_C_SOURCE 200809L
#endif
#endif
#endif

#include "pion_prof.h"

#include <errno.h>
#include <inttypes.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#if defined(__GNUC__) || defined(__clang__)
__attribute__((noinline, used))
#endif
void pion_prof_anchor(void) {
    static volatile int sink = 0;
    sink = sink + 1;
}

#if (defined(__GNUC__) || defined(__clang__)) && !defined(_WIN32)
__attribute__((weak))
#endif
uint32_t pion_prof_build_modes = PION_PROF_ALL;

uint32_t pion_prof_active_modes = 0u;

extern void *pion_alloc(uint32_t payload_size, uint16_t type_tag, void (*drop_fn)(void *));
extern void *pion_alloc_uninit(uint32_t payload_size, uint16_t type_tag, void (*drop_fn)(void *));
extern void pion_rc_inc(void *obj);
extern void pion_rc_dec(void *obj);

#ifdef _WIN32
/* Phase 1: native profiling on Windows is unsupported at CLI level;
 * provide clean -Werror-free stubs so cross-platform builds always succeed. */
void pion_prof_init(void) {}
void pion_prof_flush(void) {}
int pion_prof_snapshot(const char *path) { (void)path; return -1; }
void pion_prof_pause(void) {}
void pion_prof_resume(void) {}
void pion_prof_reset(void) {}
void pion_prof_thread_init(void) {}
void pion_prof_stack_switch(const void *lo, const void *hi, const void **old_lo, const void **old_hi) {
    (void)lo; (void)hi;
    if (old_lo) *old_lo = NULL;
    if (old_hi) *old_hi = NULL;
}
void pion_prof_stack_switched(void) {}
void pion_prof_on_alloc(void *obj, uint32_t payload_size, size_t alloc_bytes,
                        uint16_t type_tag, void *drop_fn, int is_large) {
    (void)obj; (void)payload_size; (void)alloc_bytes;
    (void)type_tag; (void)drop_fn; (void)is_large;
}
void pion_prof_on_retire(void *obj, size_t alloc_bytes, uint16_t type_tag,
                         void *drop_fn, int is_large) {
    (void)obj; (void)alloc_bytes; (void)type_tag;
    (void)drop_fn; (void)is_large;
}
void pion_prof_on_backing_alloc(void *ptr, size_t bytes) { (void)ptr; (void)bytes; }
void pion_prof_on_backing_free(void *ptr, size_t bytes) { (void)ptr; (void)bytes; }
void pion_prof_on_backing_realloc(int had_old, size_t old_bytes,
                                  void *new_ptr, size_t new_bytes) {
    (void)had_old; (void)old_bytes; (void)new_ptr; (void)new_bytes;
}
void pion_prof_on_reserved_add(size_t bytes) { (void)bytes; }
void pion_prof_on_reserved_sub(size_t bytes) { (void)bytes; }
void pion_prof_on_rc_inc(uint16_t type_tag, int is_atomic, int is_immortal) {
    (void)type_tag; (void)is_atomic; (void)is_immortal;
}
void pion_prof_on_rc_dec(uint16_t type_tag, int is_atomic, int is_immortal) {
    (void)type_tag; (void)is_atomic; (void)is_immortal;
}
void pion_prof_on_rc_destroy(uint16_t type_tag) { (void)type_tag; }
void pion_prof_on_rc_freeze(uint16_t type_tag, int is_immortal) {
    (void)type_tag; (void)is_immortal;
}
void *pion_prof_alloc_site(uint32_t payload_size, uint16_t type_tag,
                           void (*drop_fn)(void *), uint64_t site_id) {
    (void)site_id;
    return pion_alloc(payload_size, type_tag, drop_fn);
}
void *pion_prof_alloc_uninit_site(uint32_t payload_size, uint16_t type_tag,
                                  void (*drop_fn)(void *), uint64_t site_id) {
    (void)site_id;
    return pion_alloc_uninit(payload_size, type_tag, drop_fn);
}
void pion_prof_rc_inc_site(void *obj, uint64_t site_id) {
    (void)site_id;
    pion_rc_inc(obj);
}
void pion_prof_rc_dec_site(void *obj, uint64_t site_id) {
    (void)site_id;
    pion_rc_dec(obj);
}
void pion_prof_hook_entries(uint64_t out[4]) {
    for (int i = 0; i < 4; i++) out[i] = 0u;
}
void pion_prof_flush_for_test(void (*after_ctrl_unlock)(void)) {
    (void)after_ctrl_unlock;
}
int pion_prof_stack_at_for_test(const void *sp, const void **lo, const void **hi) {
    (void)sp; (void)lo; (void)hi;
    return 0;
}
int32_t pion_rt_budget_counters(int64_t *out, int32_t count) {
    if (out && count > 0) memset(out, 0, (size_t)count * sizeof(int64_t));
    return 0;
}

#else /* POSIX (Linux / macOS) */

#include <fcntl.h>
#include <pthread.h>
#include <sched.h>
#include <signal.h>
#include <sys/resource.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>
#if defined(__APPLE__)
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <mach-o/dyld.h>
#include <sys/event.h>
#include <libproc.h>
#include <limits.h>
#if defined(__arm64e__)
#include <ptrauth.h>
#endif
#else
#include <ucontext.h>
#endif
#if defined(__linux__)
#include <linux/perf_event.h>
#include <sys/syscall.h>
#endif

/* ============================================================================
 * Configuration & Globals
 * ============================================================================ */

#define PION_PROF_MAX_TAGS      32u
#define PION_PROF_CPU_SLOTS     65536u
#define PION_PROF_CPU_MASK      (PION_PROF_CPU_SLOTS - 1u)
#define PION_PROF_CPU_PROBE     32u
#define PION_PROF_TYPE_SLOTS    4096u
#define PION_PROF_TYPE_MASK     (PION_PROF_TYPE_SLOTS - 1u)
#define PION_PROF_SITE_SLOTS    16384u
#define PION_PROF_SITE_MASK     (PION_PROF_SITE_SLOTS - 1u)
#define PION_PROF_SITE_PROBE    64u
#define PION_PROF_SITE_ALLOC    1u
#define PION_PROF_SITE_RC_INC   2u
#define PION_PROF_SITE_RC_DEC   3u
/* Deepest call stack kept per sample (frames[0] = sampled PC / innermost
 * caller). Deeper stacks keep their innermost frames and are counted in
 * PionProfNotWhole.truncated. Frames live in shared pools sized
 * by what was actually captured, so the depth limit costs no per-entry memory. */
#define PION_PROF_MAX_FRAMES    128u
/* Distinct alloc / RC / backing stacks kept (`PION_PROF_MAX_STACKS`, clamped
 * to [MIN, MAX]); the table still grows from 512 entries on demand. */
#define PION_PROF_MAX_STACKS_DEFAULT 262144u
#define PION_PROF_MAX_STACKS_MIN     1024u
#define PION_PROF_MAX_STACKS_MAX     1048576u
/* Longest repeated block (in frames) folded by pion_prof_fold_cycles. */
#define PION_PROF_FOLD_MAX_PERIOD    4u
#define PION_PROF_MAX_RETAINED  1048576u

typedef enum {
    PION_STACK_ALLOC   = 1,
    PION_STACK_RC      = 2,
    PION_STACK_BACKING = 3,
    /* Alloc / RC events with no compiler site id (`prof_sid == 0`): reached
     * from inside a runtime helper (`pion_str_concat`, `pion_arr_new`, ...)
     * or a build without site attribution. Flushed as `alloc_rt` / `rc_rt`
     * so `pionc profile` can split `*:runtime_internal` by user call site. */
    PION_STACK_ALLOC_RT = 4,
    PION_STACK_RC_RT    = 5
} PionProfStackKind;

/* How the walk of a stack ended: at its outermost frame, at the depth limit, or
 * before both, where it could not go on. */
typedef enum { PION_WALK_WHOLE, PION_WALK_TRUNCATED, PION_WALK_INCOMPLETE } PionProfWalkEnd;

/* Stacks that lack their outer frames, by the reason. */
typedef struct {
    _Atomic uint64_t truncated;
    _Atomic uint64_t incomplete;
} PionProfNotWhole;

typedef struct {
    _Atomic uintptr_t pc;
    _Atomic uint64_t count;
} PionProfCpuSlot;

typedef struct {
    _Atomic uint64_t alloc_count;
    _Atomic uint64_t alloc_bytes;
    _Atomic uint64_t free_count;
    _Atomic uint64_t free_bytes;
    _Atomic uint64_t rc_inc;
    _Atomic uint64_t rc_dec;
    _Atomic uint64_t rc_atomic_inc;
    _Atomic uint64_t rc_atomic_dec;
    _Atomic uint64_t rc_destroy;
    _Atomic uint64_t rc_immortal;
} PionProfTagStats;

typedef struct {
    _Atomic uint32_t state; /* 0 = empty, 1 = claiming, 2 = ready */
    uint16_t type_tag;
    uintptr_t drop_fn;
    _Atomic uint64_t alloc_count;
    _Atomic uint64_t alloc_bytes;
    _Atomic uint64_t free_count;
    _Atomic uint64_t free_bytes;
} PionProfTypeSlot;

typedef struct {
    _Atomic uint32_t state; /* 0 = empty, 1 = claiming, 2 = ready */
    uint8_t op_kind;        /* 1 = alloc, 2 = rc_inc, 3 = rc_dec */
    uint64_t site_id;
    _Atomic uint64_t count;
    _Atomic uint64_t bytes;
} PionProfSiteSlot;

typedef struct {
    uint64_t hash;
    uint32_t kind;
    uint16_t tag_id;
    uint16_t depth;
    uint32_t frame_off; /* index of frames[0] in g_stack_frames */
    uint64_t count;
    uint64_t bytes;
} PionProfStackEntry;

typedef struct {
    void *ptr;
    size_t size;
    uint8_t state; /* 0 = empty, 1 = occupied, 2 = tombstone */
} PionProfLargeSlot;

typedef struct {
    void *ptr;
    size_t size;
    uint16_t tag_id;
    uint32_t stack_id; /* 1-based index into g_stacks, or 0 if unsampled */
    uint8_t state;     /* 0 = empty, 1 = occupied, 2 = tombstone */
} PionProfRetainedSlot;

/* Static lock-free CPU sample table (touched from the SIGPROF handler; on
 * macOS from the sampler thread, see pion_prof_sampler) */
static PionProfCpuSlot g_cpu_table[PION_PROF_CPU_SLOTS];
static _Atomic uint64_t g_cpu_dropped = 0;

/* Static lock-free CPU call-stack table (touched like g_cpu_table): one
 * entry per distinct frame-pointer chain, frames[0] = interrupted PC. A slot is
 * claimed (0 -> 1) by CAS, its frames are bump-allocated from g_cpu_frames,
 * filled, then published (2); readers only use published slots. Overflow of
 * either table is counted in g_cpu_stack_dropped, which turns cpu_stack_mode
 * to pc_only (cumulative times would be too small). Both are zero-filled
 * BSS: only the pages that samples actually touch become resident. */
#define PION_PROF_CPU_STACKS      8192u
#define PION_PROF_CPU_STACK_MASK  (PION_PROF_CPU_STACKS - 1u)
#define PION_PROF_CPU_FRAME_POOL  (PION_PROF_CPU_STACKS * 64u)
typedef struct {
    _Atomic uint32_t state; /* 0 = empty, 1 = claiming, 2 = ready */
    uint32_t depth;
    uint64_t hash;
    _Atomic uint64_t count;
    uint32_t frame_off; /* index of frames[0] in g_cpu_frames */
} PionProfCpuStack;
static PionProfCpuStack g_cpu_stacks[PION_PROF_CPU_STACKS];
static uintptr_t g_cpu_frames[PION_PROF_CPU_FRAME_POOL];
static _Atomic uint32_t g_cpu_frames_used = 0;
static _Atomic uint64_t g_cpu_stack_dropped = 0;
static PionProfNotWhole g_cpu_not_whole;
static _Atomic int g_prof_active = 0;
static _Atomic int g_in_handler = 0;

/* Configuration */
static _Atomic int g_init_done = 0;
static _Atomic int g_enabled = 0;
static _Atomic int g_paused = 0;
static _Atomic int g_flushed = 0;
static int g_cpu_installed = 0;
#if defined(__APPLE__)
static pid_t g_sampler_pid;
#else
static struct sigaction g_old_sigprof;
#endif

static uint32_t g_modes = 0;
static int g_counters_only = 0;
static uint32_t g_hz = 997;
static uint64_t g_sample_rate = 1;
/* 0 = off, 1 = every live object (`PION_PROF_RETAINED=1`), 2 = only live
 * objects whose alloc stack was sampled (`PION_PROF_RETAINED=sampled`). */
static int g_retained_enabled = 0;
static uint32_t g_max_stacks = PION_PROF_MAX_STACKS_DEFAULT;
/* Keep the template across fork. Even all %% pairs consume at most two
 * input bytes per output byte. Reserve one extra byte beyond the NUL. */
#define PION_PROF_PATH_CAP 4097
static char g_out_template[2 * (PION_PROF_PATH_CAP - 2) + 1];

static int pion_prof_expand_out_path(const char *src, char *dst, size_t dst_cap,
                                     unsigned long pid) {
    if (!src || !*src || dst_cap < 3) return 0;
    size_t used = 0;
    while (*src) {
        if (*src == '%' && src[1] == 'p') {
            int n = snprintf(dst + used, dst_cap - used, "%lu", pid);
            if (n < 0 || (size_t)n > dst_cap - used - 2) return 0;
            used += (size_t)n;
            src += 2;
        } else {
            if (used == dst_cap - 2) return 0;
            if (*src == '%' && src[1] == '%') src++;
            dst[used++] = *src++;
        }
    }
    dst[used] = '\0';
    return 1;
}

/* Timing */
static uint64_t g_wall_start_us = 0;
static uint64_t g_cpu_start_us = 0;
static uint64_t g_wall_accum_us = 0;
static uint64_t g_cpu_accum_us = 0;
/* Hardware instruction / cycle counters, accumulated over the same active
 * windows as g_wall_accum_us / g_cpu_accum_us (guarded by g_ctrl_mu). */
static int g_hw_counters_ok = 0;
static uint64_t g_hw_inst_start = 0;
static uint64_t g_hw_cyc_start = 0;
static uint64_t g_hw_inst_accum = 0;
static uint64_t g_hw_cyc_accum = 0;
#if defined(__linux__)
static int g_hw_fd_inst = -1;
static int g_hw_fd_cyc = -1;
#endif
static int g_flush_done = 0;
static pthread_mutex_t g_ctrl_mu = PTHREAD_MUTEX_INITIALIZER;

/* Exact per-tag and per-type counters */
static PionProfTagStats g_tags[PION_PROF_MAX_TAGS];
static PionProfTypeSlot g_types[PION_PROF_TYPE_SLOTS];
static PionProfSiteSlot g_sites[PION_PROF_SITE_SLOTS];
static _Atomic uint64_t g_site_dropped = 0;
static _Thread_local uint64_t tls_prof_site_id = 0ULL;
/* pion_prof_hook_entries: per thread, so counting adds no shared cache line. */
static _Thread_local uint64_t tls_hook_entries[4];

void pion_prof_hook_entries(uint64_t out[4]) {
    for (int i = 0; i < 4; i++) out[i] = tls_hook_entries[i];
}

/* Exact backing & reserved counters */
static _Atomic uint64_t g_backing_alloc_bytes = 0;
static _Atomic uint64_t g_backing_alloc_count = 0;
static _Atomic uint64_t g_backing_free_bytes = 0;
static _Atomic uint64_t g_reserved_bytes = 0;
static _Atomic uint64_t g_peak_reserved_bytes = 0;

/* Deterministic 1-in-N sampling counters & drop counters */
static _Atomic uint64_t g_alloc_seq = 0;
static _Atomic uint64_t g_rc_seq = 0;
static _Atomic uint64_t g_backing_seq = 0;
static _Atomic uint64_t g_dropped_alloc = 0;
static _Atomic uint64_t g_dropped_rc = 0;
static _Atomic int g_retained_truncated = 0;

/* Large-object side table (ptr -> alloc_bytes) */
static pthread_mutex_t g_large_mu = PTHREAD_MUTEX_INITIALIZER;
static PionProfLargeSlot *g_large_tab = NULL;
static size_t g_large_cap = 0;
static size_t g_large_len = 0;
static size_t g_large_used = 0;

/* Stack aggregation table */
static pthread_mutex_t g_stack_mu = PTHREAD_MUTEX_INITIALIZER;
static PionProfStackEntry *g_stacks = NULL;
static uint32_t g_stacks_len = 0;
static uint32_t g_stacks_cap = 0;
static uint32_t *g_stack_buckets = NULL;
static size_t g_stack_bucket_cap = 0;
static uintptr_t *g_stack_frames = NULL; /* frames of g_stacks, by frame_off */
static uint32_t g_stack_frames_len = 0;
static uint32_t g_stack_frames_cap = 0;
static PionProfNotWhole g_alloc_not_whole; /* alloc + backing */
static PionProfNotWhole g_rc_not_whole;

/* Retained live-object table */
static pthread_mutex_t g_retained_mu = PTHREAD_MUTEX_INITIALIZER;
static PionProfRetainedSlot *g_retained_tab = NULL;
static size_t g_retained_cap = 0;
static size_t g_retained_len = 0;
static size_t g_retained_used = 0;

/* The stack [lo, hi). `end` is where the record of its outermost frame lies, or 0 if
 * all that is known of it is that the frame pointer saved there is 0. */
typedef struct {
    uintptr_t lo;
    uintptr_t hi;
    uintptr_t end;
} PionProfStackRange;

/* The stacks where a CPU sample may find a thread. SIGPROF looks up the
 * interrupted SP here without calling pthread or touching TLS (including dyld's
 * lazy TLV resolver). A slot has two ranges: the stack its thread runs on and,
 * while it switches to another one, the stack it leaves. Only that thread writes.
 *
 * The low two bits of `state` say which ranges count, the rest how often it has
 * changed. A range is written only while it does not count, with release, and
 * whoever reads one looks at `state` again behind it: if that is no longer the
 * same, what was read may belong to two stacks and is dropped. */
#define PION_PROF_THREAD_STACKS 128u
typedef struct {
    _Atomic int taken;
    unsigned current; /* the range of the stack the thread runs on (its own business) */
    _Atomic uintptr_t state;
    struct {
        _Atomic uintptr_t lo;
        _Atomic uintptr_t hi;
        _Atomic uintptr_t end;
    } range[2];
} PionProfThreadStack;
static PionProfThreadStack g_thread_stacks[PION_PROF_THREAD_STACKS];
static pthread_key_t g_thread_stack_key;
static pthread_once_t g_thread_stack_once = PTHREAD_ONCE_INIT;
static int g_thread_stack_key_ready;

/* What a thread knows of its stacks. */
static _Thread_local struct {
    PionProfStackRange on;     /* the one it runs on */
    PionProfStackRange own;    /* the one it began on */
    PionProfThreadStack *slot; /* NULL if no CPU samples are taken, all slots were
                                * taken, or it is ending and has given its own back */
    int ready;
} tls_stacks;
static _Thread_local int tls_prof_in_hook;

/* ============================================================================
 * Helpers (hashing, PAC strip, time, platform target)
 * ============================================================================ */

static inline uintptr_t pion_prof_strip_pac(uintptr_t addr) {
#if defined(__aarch64__) && defined(__has_feature) && defined(__has_builtin)
#if __has_feature(ptrauth_calls) && __has_builtin(__builtin_ptrauth_strip)
    return (uintptr_t)__builtin_ptrauth_strip((void *)addr, 0);
#endif
#endif
#if defined(__aarch64__) && (defined(__GNUC__) || defined(__clang__))
    register uintptr_t x30 __asm__("x30") = addr;
    __asm__ volatile("hint #7" : "+r"(x30));
    return x30;
#endif
    return addr;
}

/* A walk along the saved frame pointers of a stack, outwards. It reads only words
 * in [lo, hi), and each frame record has to be aligned and to lie above the one
 * before: so it ends, and never leaves mapped memory, whatever a frame pointer
 * holds. */
typedef struct {
    uintptr_t fp;     /* next frame record */
    uintptr_t lo;     /* moves up behind each record */
    uintptr_t hi;
    uintptr_t at;     /* the last one that was read, or 0 */
} PionProfWalk;

/* The return address in the next frame record, 0 at the end of the walk. */
static inline uintptr_t pion_prof_walk_up(PionProfWalk *w) {
    uintptr_t fp = w->fp;
    if ((fp & (sizeof(uintptr_t) - 1u)) != 0 || fp < w->lo || fp >= w->hi ||
        w->hi - fp < 2u * sizeof(uintptr_t)) return 0;
    const uintptr_t *record = (const uintptr_t *)fp;
    w->fp = record[0];
    w->lo = fp + 1u;
    w->at = fp;
    return pion_prof_strip_pac(record[1]);
}

/* Walks a stack with that `end` and puts its callers into out[n..max), without the
 * first `skip`. Returns how many `out` has then. */
static inline uint16_t pion_prof_walk(PionProfWalk w, uintptr_t end, int skip, uintptr_t *out,
                                      uint16_t n, uint16_t max, PionProfWalkEnd *how) {
    uintptr_t caller;
    while ((caller = pion_prof_walk_up(&w)) != 0) {
        if (skip-- > 0) continue;
        if (n == max) {
            *how = PION_WALK_TRUNCATED;
            return n;
        }
        out[n++] = caller > 1u ? (caller - 1u) : caller;
    }
    int whole = w.at != 0 && (end != 0 ? w.at == end : w.fp == 0);
    *how = whole ? PION_WALK_WHOLE : PION_WALK_INCOMPLETE;
    return n;
}

static inline void pion_prof_count_walk(PionProfNotWhole *n, PionProfWalkEnd how) {
    if (how == PION_WALK_TRUNCATED) atomic_fetch_add_explicit(&n->truncated, 1, memory_order_relaxed);
    if (how == PION_WALK_INCOMPLETE) atomic_fetch_add_explicit(&n->incomplete, 1, memory_order_relaxed);
}

static inline uint64_t pion_prof_mix64(uint64_t x) {
    x ^= x >> 33;
    x *= 0xff51afd7ed558ccdULL;
    x ^= x >> 33;
    x *= 0xc4ceb9fe1a85ec53ULL;
    x ^= x >> 33;
    return x;
}

static uint64_t pion_prof_now_wall_us(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) return 0;
    return (uint64_t)ts.tv_sec * 1000000ULL + (uint64_t)(ts.tv_nsec / 1000L);
}

static uint64_t pion_prof_now_cpu_us(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &ts) != 0) return 0;
    return (uint64_t)ts.tv_sec * 1000000ULL + (uint64_t)(ts.tv_nsec / 1000L);
}

/* User-space instructions retired and CPU cycles, without privileges:
 * Linux perf_event_open on the calling thread (inherited by the threads it
 * spawns, which fold in when they exit), macOS proc_pid_rusage for the whole
 * process. Unavailable counters (no PMU, containers, perf_event_paranoid,
 * seccomp, other platforms) leave g_hw_counters_ok = 0 silently. */
#if defined(__linux__)
static int pion_prof_hw_open(uint64_t config, int group_fd) {
    struct perf_event_attr attr;
    memset(&attr, 0, sizeof(attr));
    attr.type = PERF_TYPE_HARDWARE;
    attr.size = sizeof(attr);
    attr.config = config;
    attr.inherit = 1;
    attr.exclude_kernel = 1;
    attr.exclude_hv = 1;
    long fd = syscall(__NR_perf_event_open, &attr, 0, -1, group_fd, PERF_FLAG_FD_CLOEXEC);
    return fd < 0 ? -1 : (int)fd;
}

static int pion_prof_hw_read_fd(int fd, uint64_t *out) {
    uint64_t v = 0;
    ssize_t r;
    do {
        r = read(fd, &v, sizeof(v));
    } while (r < 0 && errno == EINTR);
    if (r != (ssize_t)sizeof(v)) return 0;
    *out = v;
    return 1;
}
#endif

static int pion_prof_hw_read(uint64_t *inst, uint64_t *cyc) {
#if defined(__linux__)
    if (g_hw_fd_inst < 0 || g_hw_fd_cyc < 0) return 0;
    return pion_prof_hw_read_fd(g_hw_fd_inst, inst) && pion_prof_hw_read_fd(g_hw_fd_cyc, cyc);
#elif defined(__APPLE__)
    struct rusage_info_v4 ri;
    memset(&ri, 0, sizeof(ri));
    if (proc_pid_rusage(getpid(), RUSAGE_INFO_V4, (rusage_info_t *)&ri) != 0) return 0;
    *inst = ri.ri_instructions;
    *cyc = ri.ri_cycles;
    return 1;
#else
    (void)inst;
    (void)cyc;
    return 0;
#endif
}

static void pion_prof_hw_close(void) {
#if defined(__linux__)
    if (g_hw_fd_cyc >= 0) close(g_hw_fd_cyc);
    if (g_hw_fd_inst >= 0) close(g_hw_fd_inst);
    g_hw_fd_cyc = -1;
    g_hw_fd_inst = -1;
#endif
}

static void pion_prof_hw_init(void) {
    int saved_errno = errno;
#if defined(__linux__)
    g_hw_fd_inst = pion_prof_hw_open(PERF_COUNT_HW_INSTRUCTIONS, -1);
    if (g_hw_fd_inst >= 0) g_hw_fd_cyc = pion_prof_hw_open(PERF_COUNT_HW_CPU_CYCLES, g_hw_fd_inst);
#endif
    uint64_t inst = 0, cyc = 0;
    /* macOS reports zeros where the counters are not maintained (e.g. some VMs). */
    g_hw_counters_ok = pion_prof_hw_read(&inst, &cyc)
#if defined(__APPLE__)
                       && inst != 0 && cyc != 0
#endif
        ;
    if (!g_hw_counters_ok) {
        pion_prof_hw_close();
        inst = 0;
        cyc = 0;
    }
    g_hw_inst_start = inst;
    g_hw_cyc_start = cyc;
    errno = saved_errno;
}

/* A counter that stops reading mid-run makes the whole measurement unreliable:
 * report it as unavailable rather than a partial or stale-window total. */
static void pion_prof_hw_fail_locked(void) {
    pion_prof_hw_close();
    g_hw_counters_ok = 0;
    g_hw_inst_accum = 0;
    g_hw_cyc_accum = 0;
}

/* Adds the counts since the last (re)start to the accumulators. */
static void pion_prof_hw_accum_locked(void) {
    if (!g_hw_counters_ok) return;
    uint64_t inst = 0, cyc = 0;
    if (!pion_prof_hw_read(&inst, &cyc)) {
        pion_prof_hw_fail_locked();
        return;
    }
    if (inst >= g_hw_inst_start) g_hw_inst_accum += inst - g_hw_inst_start;
    if (cyc >= g_hw_cyc_start) g_hw_cyc_accum += cyc - g_hw_cyc_start;
    g_hw_inst_start = inst;
    g_hw_cyc_start = cyc;
}

static void pion_prof_hw_restart_locked(void) {
    if (!g_hw_counters_ok) return;
    uint64_t inst = 0, cyc = 0;
    if (!pion_prof_hw_read(&inst, &cyc)) {
        pion_prof_hw_fail_locked();
        return;
    }
    g_hw_inst_start = inst;
    g_hw_cyc_start = cyc;
}

static uint64_t pion_prof_peak_rss_kb(void) {
    struct rusage ru;
    if (getrusage(RUSAGE_SELF, &ru) != 0) return 0;
#if defined(__APPLE__)
    return (uint64_t)ru.ru_maxrss / 1024ULL;
#else
    return (uint64_t)ru.ru_maxrss;
#endif
}

static const char *pion_prof_target_name(void) {
#if defined(__APPLE__) && defined(__aarch64__)
    return "arm64_apple";
#elif defined(__APPLE__) && defined(__x86_64__)
    return "amd64_apple";
#elif defined(__linux__) && defined(__x86_64__)
    return "amd64_sysv";
#elif defined(__linux__) && defined(__aarch64__)
    return "arm64";
#else
    return "unknown";
#endif
}

static void pion_prof_self_exe(char *buf, size_t cap) {
    if (cap == 0) return;
    buf[0] = '\0';
#if defined(__linux__)
    ssize_t n = readlink("/proc/self/exe", buf, cap - 1);
    if (n > 0) buf[n] = '\0';
#elif defined(__APPLE__)
    uint32_t sz = (uint32_t)cap;
    char raw[PATH_MAX];
    uint32_t rsz = (uint32_t)sizeof(raw);
    if (_NSGetExecutablePath(raw, &rsz) == 0) {
        char resolved[PATH_MAX];
        if (realpath(raw, resolved) != NULL) {
            snprintf(buf, cap, "%s", resolved);
        } else {
            snprintf(buf, cap, "%s", raw);
        }
    }
    (void)sz;
#endif
}

/* ============================================================================
 * Signal-Safe CPU Sampler
 * ============================================================================ */

/* The registers of a sampled thread: what its signal handler received, or on
 * macOS what the sampler thread read from it. */
#if defined(__APPLE__) && defined(__aarch64__)
typedef arm_thread_state64_t PionProfRegs;
#define PION_PROF_REGS_FLAVOR ARM_THREAD_STATE64
#define PION_PROF_REGS_COUNT  ARM_THREAD_STATE64_COUNT
#elif defined(__APPLE__)
typedef x86_thread_state64_t PionProfRegs;
#define PION_PROF_REGS_FLAVOR x86_THREAD_STATE64
#define PION_PROF_REGS_COUNT  x86_THREAD_STATE64_COUNT
#else
typedef ucontext_t PionProfRegs;
#endif

static inline uintptr_t pion_prof_extract_pc(const PionProfRegs *uc) {
    uintptr_t pc = 0;
#if defined(__linux__) && defined(__x86_64__)
    pc = (uintptr_t)uc->uc_mcontext.gregs[REG_RIP];
#elif defined(__linux__) && defined(__aarch64__)
    pc = (uintptr_t)uc->uc_mcontext.pc;
#elif defined(__APPLE__) && defined(__arm64e__) && __DARWIN_OPAQUE_ARM_THREAD_STATE64
    pc = (uintptr_t)uc->__opaque_pc;
#elif defined(__APPLE__) && defined(__aarch64__)
    pc = (uintptr_t)uc->__pc;
#elif defined(__APPLE__) && defined(__x86_64__)
    pc = (uintptr_t)uc->__rip;
#else
    (void)uc;
#endif
    return pion_prof_strip_pac(pc);
}

/* Interrupted frame pointer and stack pointer. */
static inline void pion_prof_extract_fp_sp(const PionProfRegs *uc, uintptr_t *fp, uintptr_t *sp) {
    *fp = 0;
    *sp = 0;
#if defined(__linux__) && defined(__x86_64__)
    *fp = (uintptr_t)uc->uc_mcontext.gregs[REG_RBP];
    *sp = (uintptr_t)uc->uc_mcontext.gregs[REG_RSP];
#elif defined(__linux__) && defined(__aarch64__)
    *fp = (uintptr_t)uc->uc_mcontext.regs[29];
    *sp = (uintptr_t)uc->uc_mcontext.sp;
#elif defined(__APPLE__) && defined(__arm64e__) && __DARWIN_OPAQUE_ARM_THREAD_STATE64
    /* The registers are observations. Strip data PAC without authenticating
     * and only use the resulting frame pointer after stack-range validation. */
    *fp = (uintptr_t)ptrauth_strip(uc->__opaque_fp,
                                  ptrauth_key_process_independent_data);
    *sp = (uintptr_t)ptrauth_strip(uc->__opaque_sp,
                                  ptrauth_key_process_independent_data);
#elif defined(__APPLE__) && defined(__aarch64__)
    *fp = (uintptr_t)uc->__fp;
    *sp = (uintptr_t)uc->__sp;
#elif defined(__APPLE__) && defined(__x86_64__)
    *fp = (uintptr_t)uc->__rbp;
    *sp = (uintptr_t)uc->__rsp;
#else
    (void)uc;
#endif
}

/* Finds the stack that `sp` lies on. Of a thread's two that both hold it (one made of
 * memory on the other) it is the smaller. One made of memory on another thread's stack
 * may be taken for that whole stack: a walk stays in mapped memory all the same, and
 * counts as incomplete. */
static inline PionProfStackRange pion_prof_find_stack(uintptr_t sp) {
    PionProfStackRange found = {0, 0, 0};
    for (unsigned i = 0; i < PION_PROF_THREAD_STACKS && found.hi == 0; i++) {
        PionProfThreadStack *slot = &g_thread_stacks[i];
        uintptr_t state = atomic_load_explicit(&slot->state, memory_order_acquire);
        for (unsigned k = 0; k < 2u; k++) {
            if ((state & ((uintptr_t)1u << k)) == 0) continue;
            PionProfStackRange r;
            r.lo = atomic_load_explicit(&slot->range[k].lo, memory_order_acquire);
            r.hi = atomic_load_explicit(&slot->range[k].hi, memory_order_acquire);
            r.end = atomic_load_explicit(&slot->range[k].end, memory_order_acquire);
            if (r.lo <= sp && sp < r.hi && (found.hi == 0 || r.hi - r.lo < found.hi - found.lo) &&
                atomic_load_explicit(&slot->state, memory_order_relaxed) == state) found = r;
        }
    }
    return found;
}

/* Async-signal-safe frame-pointer walk of the interrupted thread. Only reads
 * words inside [sp, stack top): the live part of the stack, always mapped. A
 * frameless leaf or a sample in a prologue shows as its caller's caller (the
 * immediate caller is skipped); a thread on a stack with unknown bounds yields
 * only frames[0]. */
static uint16_t pion_prof_signal_stack(const PionProfRegs *uc, uintptr_t pc, uintptr_t *out,
                                       PionProfWalkEnd *how) {
    out[0] = pc;
    uintptr_t fp, sp;
    pion_prof_extract_fp_sp(uc, &fp, &sp);
    PionProfStackRange on = pion_prof_find_stack(sp);
    PionProfWalk w = {.fp = fp, .lo = sp, .hi = on.hi};
    return pion_prof_walk(w, on.end, 0, out, 1, PION_PROF_MAX_FRAMES, how);
}

static void pion_prof_record_cpu_stack(const uintptr_t *frames, uint16_t depth) {
    uint64_t h = 0x9e3779b97f4a7c15ULL ^ (uint64_t)depth;
    for (uint16_t i = 0; i < depth; i++) h = pion_prof_mix64(h ^ (uint64_t)frames[i]);
    if (h == 0) h = 1;
    uint32_t idx = (uint32_t)h & PION_PROF_CPU_STACK_MASK;
    for (uint32_t step = 0; step < PION_PROF_CPU_PROBE; step++) {
        PionProfCpuStack *e = &g_cpu_stacks[(idx + step) & PION_PROF_CPU_STACK_MASK];
        uint32_t st = atomic_load_explicit(&e->state, memory_order_acquire);
        if (st == 0) {
            uint32_t exp = 0;
            if (atomic_compare_exchange_strong_explicit(&e->state, &exp, 1,
                                                        memory_order_acq_rel, memory_order_acquire)) {
                /* Bump-allocate the frames. The pre-check keeps the counter from
                 * running away (and wrapping) once the pool is full: it can only
                 * overshoot by one in-flight depth per concurrent thread. */
                uint32_t off = PION_PROF_CPU_FRAME_POOL;
                if (atomic_load_explicit(&g_cpu_frames_used, memory_order_relaxed) <=
                    PION_PROF_CPU_FRAME_POOL - (uint32_t)depth) {
                    off = atomic_fetch_add_explicit(&g_cpu_frames_used, (uint32_t)depth,
                                                    memory_order_relaxed);
                }
                if (off > PION_PROF_CPU_FRAME_POOL - (uint32_t)depth) {
                    atomic_store_explicit(&e->state, 0, memory_order_release);
                    break;
                }
                e->hash = h;
                e->depth = depth;
                e->frame_off = off;
                for (uint16_t i = 0; i < depth; i++) g_cpu_frames[off + i] = frames[i];
                atomic_store_explicit(&e->count, 1, memory_order_relaxed);
                atomic_store_explicit(&e->state, 2, memory_order_release);
                return;
            }
            st = exp;
        }
        if (st == 2 && e->hash == h && e->depth == depth) {
            const uintptr_t *ef = &g_cpu_frames[e->frame_off];
            uint16_t i = 0;
            while (i < depth && ef[i] == frames[i]) i++;
            if (i == depth) {
                atomic_fetch_add_explicit(&e->count, 1, memory_order_relaxed);
                return;
            }
        }
    }
    atomic_fetch_add_explicit(&g_cpu_stack_dropped, 1, memory_order_relaxed);
}

/* Counts one sample; frames[0] is the sampled PC. */
static void pion_prof_record_cpu(const uintptr_t *frames, uint16_t depth, PionProfWalkEnd how) {
    pion_prof_count_walk(&g_cpu_not_whole, how);
    uintptr_t pc = frames[0];
    uint32_t idx = (uint32_t)pion_prof_mix64((uint64_t)pc) & PION_PROF_CPU_MASK;
    int stored = 0;
    for (uint32_t step = 0; step < PION_PROF_CPU_PROBE; step++) {
        uint32_t slot = (idx + step) & PION_PROF_CPU_MASK;
        uintptr_t cur = atomic_load_explicit(&g_cpu_table[slot].pc, memory_order_relaxed);
        if (cur == pc) {
            atomic_fetch_add_explicit(&g_cpu_table[slot].count, 1, memory_order_relaxed);
            stored = 1;
            break;
        }
        if (cur == 0) {
            uintptr_t expected = 0;
            if (atomic_compare_exchange_strong_explicit(
                    &g_cpu_table[slot].pc, &expected, pc,
                    memory_order_acq_rel, memory_order_relaxed)) {
                atomic_fetch_add_explicit(&g_cpu_table[slot].count, 1, memory_order_relaxed);
                stored = 1;
                break;
            }
            if (expected == pc) {
                atomic_fetch_add_explicit(&g_cpu_table[slot].count, 1, memory_order_relaxed);
                stored = 1;
                break;
            }
        }
    }
    if (!stored) {
        atomic_fetch_add_explicit(&g_cpu_dropped, 1, memory_order_relaxed);
    }
    pion_prof_record_cpu_stack(frames, depth);
}

#if defined(__APPLE__)
/* CPU samples on macOS come from a thread of the profiler, not from a signal.
 * The kernel hands a SIGPROF posted by ITIMER_PROF to a thread only when that
 * thread next enters the kernel, so a program that computes and now and then
 * touches a fresh page had almost all its samples on the instructions that
 * fault. The sampler stops one thread at a time for as long as it takes to
 * read its registers and walk its stack: the PC is where the thread really is.
 *
 * It looks once in every period, at a random instant of it, and counts one
 * sample for each thread that computes then. The samples a piece of code can
 * expect are so about its CPU time divided by the period, in bursts or not
 * (SPEC.md lists what remains wrong). Time spent before the profile, while paused
 * or before a reset cannot become a sample.
 *
 * Between thread_suspend and thread_resume the sampler takes no lock and
 * allocates nothing: the stopped thread may hold any lock of the process. */
static uint64_t g_look_seed; /* sampler thread only */
static uint32_t g_look_cores = 1;
static _Atomic mach_port_t g_snap_port = MACH_PORT_NULL;

static uint64_t pion_prof_look_random(void) {
    g_look_seed += 0x9e3779b97f4a7c15ULL;
    return pion_prof_mix64(g_look_seed);
}

static int pion_prof_thread_runs(mach_port_t port, uint64_t *cpu_ns) {
    thread_extended_info_data_t info;
    mach_msg_type_number_t n = THREAD_EXTENDED_INFO_COUNT;
    if (thread_info(port, THREAD_EXTENDED_INFO, (thread_info_t)&info, &n) != KERN_SUCCESS) return 0;
    *cpu_ns = info.pth_user_time + info.pth_system_time;
    return info.pth_run_state == TH_STATE_RUNNING;
}

/* A program for macOS 11 binds these on their first call, under a lock of dyld
 * that a stopped thread may hold: call each of them once, on no thread, before
 * any thread is stopped. runtime/test_prof_signal.sh checks the list. */
__attribute__((noinline))
static void pion_prof_sample_bind(void) {
    PionProfRegs regs;
    mach_msg_type_number_t n = PION_PROF_REGS_COUNT;
    thread_extended_info_data_t info;
    mach_msg_type_number_t info_n = THREAD_EXTENDED_INFO_COUNT;
    (void)thread_info(MACH_PORT_NULL, THREAD_EXTENDED_INFO, (thread_info_t)&info, &info_n);
    (void)thread_suspend(MACH_PORT_NULL);
    (void)thread_get_state(MACH_PORT_NULL, PION_PROF_REGS_FLAVOR, (thread_state_t)&regs, &n);
    (void)thread_resume(MACH_PORT_NULL);
}

/* Whether the instruction before `pc` is a system call: where a thread is that
 * waited in the kernel. The kernel reads it, because `pc` may be an address that
 * nothing is mapped at, or code that may only run: no system call then.
 *
 * Out of line and not for a stopped thread: nothing binds vm_read_overwrite before. */
__attribute__((noinline))
static int pion_prof_after_syscall(uintptr_t pc) {
#if defined(__aarch64__)
    static const uint8_t call[] = {0x01, 0x10, 0x00, 0xd4}; /* svc #0x80 */
#else
    static const uint8_t call[] = {0x0f, 0x05}; /* syscall */
#endif
    uint8_t code[sizeof(call)];
    vm_size_t n = 0;
    return vm_read_overwrite(mach_task_self(), pc - sizeof(call), sizeof(call), (vm_address_t)code, &n) == KERN_SUCCESS &&
           n == sizeof(call) && memcmp(code, call, sizeof(call)) == 0;
}

/* Reads the stack of `port`, seen running after `*cpu_ns` of CPU time, brings that
 * time up to date and returns the depth, 0 for no sample. The kernel counts it when
 * a thread leaves its core. If it has not grown once the thread is stopped, the
 * thread had no core. After a system call it has woken and waits for one: no
 * sample. Elsewhere it lost its core, often to the sampler: what it computes counts.
 *
 * Out of line: runtime/test_prof_signal.sh checks its machine code. */
__attribute__((noinline))
static uint16_t pion_prof_sample_thread(mach_port_t port, uint64_t *cpu_ns, uintptr_t *frames,
                                        PionProfWalkEnd *how) {
    uint16_t depth = 0;
    uintptr_t pc = 0;
    if (thread_suspend(port) != KERN_SUCCESS) return 0;
    uint64_t seen_ns = *cpu_ns;
    PionProfRegs regs;
    mach_msg_type_number_t n = PION_PROF_REGS_COUNT;
    if (thread_get_state(port, PION_PROF_REGS_FLAVOR, (thread_state_t)&regs, &n) == KERN_SUCCESS) {
        pc = pion_prof_extract_pc(&regs);
        (void)pion_prof_thread_runs(port, cpu_ns);
        if (pc != 0) depth = pion_prof_signal_stack(&regs, pc, frames, how);
    }
    (void)thread_resume(port);
    if (depth != 0 && *cpu_ns == seen_ns && pion_prof_after_syscall(pc)) depth = 0;
    return depth;
}

/* The interrupt of the sampler's timer also fires the timers of the program that
 * macOS may fire early, those of every `usleep` for instance: threads wake at the
 * very instant of a look, and what they do after a timed wait was counted up to
 * five times too often. No timer of a thread avoids that. But the samples a thread
 * can expect are known, its CPU time divided by the period, so it gets no more than
 * that and PION_PROF_QUOTA_SPARE, which leaves chance its room. A pause or a reset
 * starts all counts again.
 *
 * The slot of a thread is one of PION_PROF_QUOTA_PROBES; when all are taken, the
 * thread seen longest ago gives up its own, so that no two threads take a slot
 * from each other in every look. */
#define PION_PROF_QUOTA_SLOTS 1024u
#define PION_PROF_QUOTA_PROBES 4u
#define PION_PROF_QUOTA_SPARE 4u
typedef struct {
    mach_port_t port;
    uint32_t samples;
    uint64_t start_ns; /* CPU time of the thread at the start of the count */
    uint64_t last_ns;  /* and when last seen */
    uint64_t look;     /* the look that saw it last */
} PionProfQuota;
static PionProfQuota g_quota[PION_PROF_QUOTA_SLOTS]; /* sampler thread only */
static uint64_t g_look;                              /* sampler thread only */
static _Atomic uint64_t g_pauses;

static PionProfQuota *pion_prof_quota(mach_port_t port, uint64_t cpu_ns) {
    PionProfQuota *q = NULL;
    for (uint32_t i = 0; i < PION_PROF_QUOTA_PROBES; i++) {
        PionProfQuota *slot = &g_quota[(MACH_PORT_INDEX(port) + i) % PION_PROF_QUOTA_SLOTS];
        if (slot->port == port) {
            q = slot;
            break;
        }
        if (q == NULL || slot->look < q->look) q = slot;
    }
    /* macOS gives a port name to a new thread again after 16 others. Less CPU time
     * than when last seen: such a thread. One that has as much when first seen
     * takes over the count of the old thread, which was then as short-lived: it
     * loses the spare samples that one used, or gains what it left, a few samples. */
    if (q->port != port || cpu_ns < q->last_ns) *q = (PionProfQuota){.port = port, .start_ns = cpu_ns};
    q->last_ns = cpu_ns;
    q->look = g_look;
    return q;
}

/* TH_STATE_RUNNING also covers a thread that waits for a core. Which one does
 * shows only once it is stopped (pion_prof_sample_thread). Stopping a thread also
 * hands its core to one that waits, which must not count as well: a look starts at
 * a random thread and ends after as many samples as there are cores.
 *
 * A thread is stopped right after it was seen running, before the next one is
 * asked: with many threads it would else be asleep by then, and its samples
 * would land on what it waits in. */
static void pion_prof_sample_threads(uint64_t period_ns) {
    static uintptr_t frames[PION_PROF_MAX_FRAMES];
    thread_act_array_t ports;
    mach_msg_type_number_t count = 0;
    if (task_threads(mach_task_self(), &ports, &count) != KERN_SUCCESS) return;
    mach_port_t self = pthread_mach_thread_np(pthread_self());
    mach_port_t snap = atomic_load_explicit(&g_snap_port, memory_order_relaxed);
    uint32_t samples = 0;
    g_look++;
    uint64_t random = pion_prof_look_random() >> 32;
    for (mach_msg_type_number_t i = 0; i < count; i++) {
        mach_port_t port = ports[(random + i) % count];
        uint64_t cpu_ns;
        if (samples < g_look_cores && port != self && port != snap && pion_prof_thread_runs(port, &cpu_ns)) {
            PionProfQuota *q = pion_prof_quota(port, cpu_ns);
            if (q->samples < (cpu_ns - q->start_ns) / period_ns + PION_PROF_QUOTA_SPARE) {
                PionProfWalkEnd how;
                uint16_t depth = pion_prof_sample_thread(port, &cpu_ns, frames, &how);
                q->last_ns = cpu_ns;
                if (depth != 0) {
                    pion_prof_record_cpu(frames, depth, how);
                    q->samples++;
                    samples++;
                }
            }
        }
        (void)mach_port_deallocate(mach_task_self(), port);
    }
    (void)vm_deallocate(mach_task_self(), (vm_address_t)ports, count * sizeof(ports[0]));
}

static _Atomic int g_sampler_stop = 0;

/* In a program that keeps the cores busy, a thread of the highest ordinary
 * priority was seen to wait 20 ms and more for one: busy phases would have fewer
 * looks than quiet ones. A real-time thread gets one much sooner. */
static void pion_prof_sampler_priority(void) {
    mach_timebase_info_data_t tb;
    if (mach_timebase_info(&tb) == KERN_SUCCESS && tb.numer != 0) {
        uint32_t ms = (uint32_t)(1000000ull * tb.denom / tb.numer);
        thread_time_constraint_policy_data_t policy = {
            .period = 0, .computation = ms / 2u, .constraint = ms, .preemptible = 1,
        };
        if (thread_policy_set(pthread_mach_thread_np(pthread_self()), THREAD_TIME_CONSTRAINT_POLICY,
                              (thread_policy_t)&policy, THREAD_TIME_CONSTRAINT_POLICY_COUNT) == KERN_SUCCESS) return;
    }
    (void)pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
}

/* Advance by one period unless the look landed more than a full period late.
 * A small wakeup delay crossing the boundary of `period` still belongs to
 * `period`, so it must not skip `period + 1`; a genuine multi-period stall
 * still jumps to `in` without a catch-up burst. */
static uint64_t pion_prof_next_period(uint64_t period, uint64_t start,
                                      uint64_t now, uint64_t period_ns) {
    period += 1u;
    uint64_t in = now > start ? (now - start) / period_ns : 0u;
    return in > period ? in : period;
}

uint64_t pion_prof_next_period_for_test(uint64_t period, uint64_t start,
                                        uint64_t now, uint64_t period_ns);
uint64_t pion_prof_next_period_for_test(uint64_t period, uint64_t start,
                                        uint64_t now, uint64_t period_ns) {
    return pion_prof_next_period(period, start, now, period_ns);
}

static void *pion_prof_sampler(void *arg) {
    int kq = (int)(intptr_t)arg;
    pion_prof_sampler_priority();
    uint64_t period_ns = 1000000000u / g_hz;
    uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    g_look_seed = start ^ (uint64_t)getpid();
    long cores = sysconf(_SC_NPROCESSORS_ONLN);
    if (cores > 1) g_look_cores = (uint32_t)cores;
    uint64_t period = 0; /* index of the period to look in next */
    uint64_t pauses = 0; /* those g_quota is clean of */
    while (!atomic_load_explicit(&g_sampler_stop, memory_order_acquire)) {
        uint64_t at = start + period * period_ns + pion_prof_look_random() % period_ns;
        uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        if (at > now) {
            /* NOTE_CRITICAL: no timer coalescing, whatever the priority of the process. */
            struct kevent ev;
            EV_SET(&ev, 1, EVFILT_TIMER, EV_ADD | EV_ONESHOT, NOTE_NSECONDS | NOTE_CRITICAL,
                   (intptr_t)(at - now), NULL);
            if (kevent(kq, &ev, 1, &ev, 1, NULL) < 0 && errno != EINTR) break;
            now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        }
        /* Pairs with pause/stop as the signal handler does. */
        atomic_fetch_add_explicit(&g_in_handler, 1, memory_order_seq_cst);
        if (atomic_load_explicit(&g_prof_active, memory_order_seq_cst)) {
            uint64_t n = atomic_load_explicit(&g_pauses, memory_order_relaxed);
            if (n != pauses) memset(g_quota, 0, sizeof(g_quota));
            pauses = n;
            pion_prof_sample_threads(period_ns);
        }
        atomic_fetch_sub_explicit(&g_in_handler, 1, memory_order_release);
        period = pion_prof_next_period(period, start, now, period_ns);
    }
    (void)close(kq);
    return NULL;
}

static void pion_prof_cpu_start(void) {
    if (!(g_modes & PION_PROF_CPU)) return;
    int kq = kqueue();
    if (kq < 0) return;
    (void)fcntl(kq, F_SETFD, FD_CLOEXEC);
    pion_prof_sample_bind();
    /* No signal of the program is ever handled on the sampler thread. */
    sigset_t all, old;
    sigfillset(&all);
    pthread_attr_t attr;
    pthread_t thread;
    int ok = 0;
    if (pthread_attr_init(&attr) == 0) {
        (void)pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
        (void)pthread_sigmask(SIG_SETMASK, &all, &old);
        atomic_store_explicit(&g_prof_active, 1, memory_order_release);
        g_sampler_pid = getpid();
        ok = pthread_create(&thread, &attr, pion_prof_sampler, (void *)(intptr_t)kq) == 0;
        (void)pthread_sigmask(SIG_SETMASK, &old, NULL);
        pthread_attr_destroy(&attr);
    }
    if (!ok) {
        atomic_store_explicit(&g_prof_active, 0, memory_order_release);
        (void)close(kq);
        return;
    }
    g_cpu_installed = 1;
}

/* Once samples are off: waits for the look being taken. A fork child has no
 * sampler, but may have copied the count of one its parent was taking. */
static void pion_prof_wait_samples(void) {
    if (getpid() != g_sampler_pid) return;
    while (atomic_load_explicit(&g_in_handler, memory_order_seq_cst) != 0) {
        sched_yield();
    }
}

/* After this returns nothing is sampled any more. The sampler sees the flag at
 * its next tick and ends by itself: it is not joined, so a flush on the way out
 * of the process never waits for it. */
static void pion_prof_cpu_stop_locked(void) {
    if (!g_cpu_installed) return;
    atomic_store_explicit(&g_sampler_stop, 1, memory_order_release);
    atomic_store_explicit(&g_prof_active, 0, memory_order_seq_cst);
    pion_prof_wait_samples();
    g_cpu_installed = 0;
}
#else
static void pion_prof_sigprof_handler(int sig, siginfo_t *info, void *uctx) {
    (void)sig;
    (void)info;
    /* seq_cst pairs with pause/stop (store g_prof_active, then load
     * g_in_handler): either they see this handler or it sees inactive. */
    atomic_fetch_add_explicit(&g_in_handler, 1, memory_order_seq_cst);
    if (!atomic_load_explicit(&g_prof_active, memory_order_seq_cst) || !uctx) {
        atomic_fetch_sub_explicit(&g_in_handler, 1, memory_order_release);
        return;
    }
    uintptr_t pc = pion_prof_extract_pc((const ucontext_t *)uctx);
    if (pc != 0) {
        uintptr_t frames[PION_PROF_MAX_FRAMES];
        PionProfWalkEnd how;
        uint16_t depth = pion_prof_signal_stack((const ucontext_t *)uctx, pc, frames, &how);
        pion_prof_record_cpu(frames, depth, how);
    }
    atomic_fetch_sub_explicit(&g_in_handler, 1, memory_order_release);
}

static void pion_prof_wait_samples(void) {
    while (atomic_load_explicit(&g_in_handler, memory_order_seq_cst) != 0) {
        sched_yield();
    }
}

static void pion_prof_timer_arm(uint32_t hz) {
    if (hz == 0) hz = 997;
    long usec = 1000000L / (long)hz;
    if (usec < 100) usec = 100;
    struct itimerval it;
    it.it_interval.tv_sec = usec / 1000000L;
    it.it_interval.tv_usec = usec % 1000000L;
    it.it_value = it.it_interval;
    (void)setitimer(ITIMER_PROF, &it, NULL);
}

static void pion_prof_timer_disarm(void) {
    struct itimerval zero;
    memset(&zero, 0, sizeof(zero));
    (void)setitimer(ITIMER_PROF, &zero, NULL);
}

static void pion_prof_cpu_start(void) {
    if (!(g_modes & PION_PROF_CPU)) return;
    struct itimerval cur_it;
    if (getitimer(ITIMER_PROF, &cur_it) == 0 &&
        (cur_it.it_value.tv_sec != 0 || cur_it.it_value.tv_usec != 0 ||
         cur_it.it_interval.tv_sec != 0 || cur_it.it_interval.tv_usec != 0)) {
        fprintf(stderr, "pion_prof: ITIMER_PROF already in use by host; preserving host timer and skipping CPU sampling\n");
        return;
    }
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_sigaction = pion_prof_sigprof_handler;
    sa.sa_flags = SA_SIGINFO | SA_RESTART;
    sigemptyset(&sa.sa_mask);
    if (sigaction(SIGPROF, &sa, &g_old_sigprof) == 0) {
        g_cpu_installed = 1;
        atomic_store_explicit(&g_prof_active, 1, memory_order_release);
        pion_prof_timer_arm(g_hz);
    }
}

static void pion_prof_cpu_stop_locked(void) {
    if (!g_cpu_installed) return;
    pion_prof_timer_disarm();
    atomic_store_explicit(&g_prof_active, 0, memory_order_seq_cst);
    /* Wait for any already-entered SIGPROF handler to finish.
     * If the previous disposition was SIG_DFL, keep our no-op handler installed
     * rather than restoring SIG_DFL so a queued pending SIGPROF cannot kill
     * the process during shutdown. */
    pion_prof_wait_samples();
    if ((g_old_sigprof.sa_flags & SA_SIGINFO) != 0 ||
        (g_old_sigprof.sa_handler != SIG_DFL && g_old_sigprof.sa_handler != SIG_ERR)) {
        (void)sigaction(SIGPROF, &g_old_sigprof, NULL);
    }
    g_cpu_installed = 0;
}
#endif

/* ============================================================================
 * Synchronous Stack Capture (Alloc / RC / Backing ONLY — never in signal!)
 * ============================================================================ */

static void pion_prof_thread_exit(void *value) {
    PionProfThreadStack *slot = value;
    tls_stacks.slot = NULL;
    uintptr_t state = atomic_load_explicit(&slot->state, memory_order_relaxed);
    atomic_store_explicit(&slot->state, (state | 3u) + 1u, memory_order_release);
    atomic_store_explicit(&slot->taken, 0, memory_order_release);
}

static void pion_prof_make_thread_stack_key(void) {
    g_thread_stack_key_ready = pthread_key_create(&g_thread_stack_key, pion_prof_thread_exit) == 0;
}

static void pion_prof_claim_thread_slot(void) {
    if (pthread_once(&g_thread_stack_once, pion_prof_make_thread_stack_key) != 0 ||
        !g_thread_stack_key_ready) return;
    for (unsigned i = 0; i < PION_PROF_THREAD_STACKS; i++) {
        PionProfThreadStack *slot = &g_thread_stacks[i];
        int taken = 0;
        if (!atomic_compare_exchange_strong_explicit(&slot->taken, &taken, 1,
                                                     memory_order_acquire, memory_order_relaxed)) continue;
        tls_stacks.slot = slot;
        if (pthread_setspecific(g_thread_stack_key, slot) != 0) pion_prof_thread_exit(slot);
        return;
    }
}

/* Makes tls_stacks.on the range that counts, and with it, if `leaving`, the one so far. */
static void pion_prof_publish_stack(int leaving) {
    PionProfThreadStack *slot = tls_stacks.slot;
    if (slot == NULL) return;
    uintptr_t state = atomic_load_explicit(&slot->state, memory_order_relaxed);
    uintptr_t before = state & ((uintptr_t)1u << slot->current);
    unsigned to = slot->current ^ 1u;
    /* The range to be written still counts if nobody told the end of the last switch. */
    state = (state | 3u) + 1u;
    atomic_store_explicit(&slot->state, state | before, memory_order_release);
    atomic_store_explicit(&slot->range[to].lo, tls_stacks.on.lo, memory_order_release);
    atomic_store_explicit(&slot->range[to].hi, tls_stacks.on.hi, memory_order_release);
    atomic_store_explicit(&slot->range[to].end, tls_stacks.on.end, memory_order_release);
    state += 4u;
    atomic_store_explicit(&slot->state, state | ((uintptr_t)1u << to) | (leaving ? before : 0u),
                          memory_order_release);
    slot->current = to;
}

/* The thread runs on the stack it began on. Where a walk of it ends is learned here by
 * one: the outermost frames are the C library's, and on x86-64 Linux those mostly have
 * no frame pointers, so that the last one saved is not 0 but anything. */
static void pion_prof_on_own_stack(void) {
    PionProfWalk w = {.fp = (uintptr_t)__builtin_frame_address(0),
                      .lo = tls_stacks.own.lo, .hi = tls_stacks.own.hi};
    while (pion_prof_walk_up(&w) != 0) {}
    tls_stacks.own.end = w.at;
    tls_stacks.on = tls_stacks.own;
    pion_prof_publish_stack(0);
}

void pion_prof_thread_init(void) {
    /* Before pion_prof_init (from an earlier constructor of the program) there
     * is nothing to register with yet: leave it to the call made there. */
    if (tls_stacks.ready || g_modes == 0u) return;
#if defined(__linux__)
    pthread_attr_t attr;
    if (pthread_getattr_np(pthread_self(), &attr) == 0) {
        void *addr = NULL;
        size_t sz = 0;
        if (pthread_attr_getstack(&attr, &addr, &sz) == 0 && addr != NULL && sz > 0) {
            tls_stacks.own.lo = (uintptr_t)addr;
            tls_stacks.own.hi = tls_stacks.own.lo + (uintptr_t)sz;
        }
        pthread_attr_destroy(&attr);
    }
#elif defined(__APPLE__)
    pthread_t self = pthread_self();
    void *top = pthread_get_stackaddr_np(self);
    size_t sz = pthread_get_stacksize_np(self);
    if (top != NULL && sz > 0) {
        tls_stacks.own.hi = (uintptr_t)top;
        tls_stacks.own.lo = tls_stacks.own.hi - (uintptr_t)sz;
    }
#endif
    tls_stacks.ready = 1;
    if (g_modes & PION_PROF_CPU) pion_prof_claim_thread_slot();
    pion_prof_on_own_stack();
}

/* Whether `hi` is the upper end of the stack the thread began on. No other stack ends
 * there, since the thread's first frames lie right below it. A program may have been
 * told of another lower end: the main thread's goes by RLIMIT_STACK. */
static int pion_prof_is_own(uintptr_t hi) { return hi == tls_stacks.own.hi; }

void pion_prof_stack_switch(const void *lo, const void *hi, const void **old_lo, const void **old_hi) {
    pion_prof_thread_init();
    int own = pion_prof_is_own(tls_stacks.on.hi);
    if (old_lo) *old_lo = own ? NULL : (const void *)tls_stacks.on.lo;
    if (old_hi) *old_hi = own ? NULL : (const void *)tls_stacks.on.hi;
    if (lo == NULL || pion_prof_is_own((uintptr_t)hi)) tls_stacks.on = tls_stacks.own;
    else tls_stacks.on = (PionProfStackRange){(uintptr_t)lo, (uintptr_t)hi, 0};
    pion_prof_publish_stack(1);
}

void pion_prof_stack_switched(void) {
    PionProfThreadStack *slot = tls_stacks.slot;
    if (slot == NULL) return;
    uintptr_t state = atomic_load_explicit(&slot->state, memory_order_relaxed);
    atomic_store_explicit(&slot->state, ((state | 3u) + 1u) | ((uintptr_t)1u << slot->current),
                          memory_order_release);
}

int pion_prof_stack_at_for_test(const void *sp, const void **lo, const void **hi) {
    PionProfStackRange r = pion_prof_find_stack((uintptr_t)sp);
    *lo = (const void *)r.lo;
    *hi = (const void *)r.hi;
    return r.hi != 0;
}

static uint16_t pion_prof_capture_stack(uintptr_t *out, uint16_t max_frames, int skip,
                                        PionProfNotWhole *not_whole) {
    pion_prof_thread_init();
    PionProfWalk w = {.fp = (uintptr_t)__builtin_frame_address(0),
                      .lo = tls_stacks.on.lo, .hi = tls_stacks.on.hi};
    PionProfWalkEnd how;
    uint16_t count = pion_prof_walk(w, tls_stacks.on.end, skip, out, 0, max_frames, &how);
    pion_prof_count_walk(not_whole, how);
    return count;
}

/* ============================================================================
 * Large-Object Side Table (ptr -> alloc_bytes)
 * ============================================================================ */

static void pion_prof_large_grow_locked(size_t new_cap) {
    PionProfLargeSlot *nt = (PionProfLargeSlot *)calloc(new_cap, sizeof(PionProfLargeSlot));
    if (!nt) return;
    size_t mask = new_cap - 1u;
    for (size_t i = 0; i < g_large_cap; i++) {
        if (g_large_tab[i].state == 1u) {
            size_t idx = (size_t)pion_prof_mix64((uint64_t)(uintptr_t)g_large_tab[i].ptr) & mask;
            while (nt[idx].state == 1u) idx = (idx + 1u) & mask;
            nt[idx] = g_large_tab[i];
        }
    }
    free(g_large_tab);
    g_large_tab = nt;
    g_large_cap = new_cap;
    g_large_used = g_large_len;
}

static void pion_prof_large_put(void *ptr, size_t size) {
    pthread_mutex_lock(&g_large_mu);
    if (g_large_cap == 0) {
        pion_prof_large_grow_locked(256u);
    } else if ((g_large_used + 1u) * 10u >= g_large_cap * 7u) {
        size_t ncap = (g_large_len * 2u >= g_large_cap) ? g_large_cap * 2u : g_large_cap;
        pion_prof_large_grow_locked(ncap);
    }
    if (g_large_cap > 0) {
        size_t mask = g_large_cap - 1u;
        size_t idx = (size_t)pion_prof_mix64((uint64_t)(uintptr_t)ptr) & mask;
        size_t first_tomb = SIZE_MAX;
        int inserted = 0;
        for (size_t step = 0; step < g_large_cap; step++) {
            uint8_t st = g_large_tab[idx].state;
            if (st == 0u) {
                size_t dst = (first_tomb != SIZE_MAX) ? first_tomb : idx;
                if (first_tomb == SIZE_MAX) g_large_used++;
                g_large_tab[dst].ptr = ptr;
                g_large_tab[dst].size = size;
                g_large_tab[dst].state = 1u;
                g_large_len++;
                inserted = 1;
                break;
            }
            if (st == 1u && g_large_tab[idx].ptr == ptr) {
                g_large_tab[idx].size = size;
                inserted = 1;
                break;
            }
            if (st == 2u && first_tomb == SIZE_MAX) {
                first_tomb = idx;
            }
            idx = (idx + 1u) & mask;
        }
        if (!inserted) {
            if (first_tomb != SIZE_MAX) {
                g_large_tab[first_tomb].ptr = ptr;
                g_large_tab[first_tomb].size = size;
                g_large_tab[first_tomb].state = 1u;
                g_large_len++;
            } else {
                atomic_fetch_add_explicit(&g_dropped_alloc, 1, memory_order_relaxed);
            }
        }
    } else {
        atomic_fetch_add_explicit(&g_dropped_alloc, 1, memory_order_relaxed);
    }
    pthread_mutex_unlock(&g_large_mu);
}

static size_t pion_prof_large_take(void *ptr) {
    size_t sz = 0;
    pthread_mutex_lock(&g_large_mu);
    if (g_large_cap > 0) {
        size_t mask = g_large_cap - 1u;
        size_t idx = (size_t)pion_prof_mix64((uint64_t)(uintptr_t)ptr) & mask;
        for (size_t step = 0; step < g_large_cap; step++) {
            uint8_t st = g_large_tab[idx].state;
            if (st == 0u) break;
            if (st == 1u && g_large_tab[idx].ptr == ptr) {
                sz = g_large_tab[idx].size;
                g_large_tab[idx].state = 2u;
                g_large_tab[idx].ptr = NULL;
                g_large_len--;
                break;
            }
            idx = (idx + 1u) & mask;
        }
    }
    pthread_mutex_unlock(&g_large_mu);
    return sz;
}

/* ============================================================================
 * Per-(type_tag, drop_fn) Lock-Free Table
 * ============================================================================ */

static PionProfTypeSlot *pion_prof_type_slot(uint16_t type_tag, uintptr_t drop_fn) {
    uint64_t h = pion_prof_mix64(((uint64_t)type_tag << 48) ^ (uint64_t)drop_fn);
    uint32_t idx = (uint32_t)h & PION_PROF_TYPE_MASK;
    for (uint32_t step = 0; step < PION_PROF_TYPE_SLOTS; step++) {
        uint32_t s = (idx + step) & PION_PROF_TYPE_MASK;
        uint32_t st = atomic_load_explicit(&g_types[s].state, memory_order_acquire);
        if (st == 2u) {
            if (g_types[s].type_tag == type_tag && g_types[s].drop_fn == drop_fn) {
                return &g_types[s];
            }
            continue;
        }
        if (st == 0u) {
            uint32_t expected = 0u;
            if (atomic_compare_exchange_strong_explicit(
                    &g_types[s].state, &expected, 1u,
                    memory_order_acq_rel, memory_order_acquire)) {
                g_types[s].type_tag = type_tag;
                g_types[s].drop_fn = drop_fn;
                atomic_store_explicit(&g_types[s].state, 2u, memory_order_release);
                return &g_types[s];
            }
        }
        /* Spin briefly if another thread is finishing initialization of this slot */
        while (atomic_load_explicit(&g_types[s].state, memory_order_acquire) == 1u) {
            sched_yield();
        }
        if (atomic_load_explicit(&g_types[s].state, memory_order_acquire) == 2u &&
            g_types[s].type_tag == type_tag && g_types[s].drop_fn == drop_fn) {
            return &g_types[s];
        }
    }
    return NULL;
}

/* ============================================================================
 * Per-(site_id, op_kind) Lock-Free Reason Attribution Table
 * ============================================================================ */

static PionProfSiteSlot *pion_prof_site_slot(uint64_t site_id, uint8_t op_kind) {
    if (site_id == 0ULL) return NULL;
    uint64_t h = pion_prof_mix64(site_id ^ ((uint64_t)op_kind * 0x9e3779b97f4a7c15ULL));
    uint32_t idx = (uint32_t)h & PION_PROF_SITE_MASK;
    for (uint32_t step = 0; step < PION_PROF_SITE_PROBE; step++) {
        uint32_t s = (idx + step) & PION_PROF_SITE_MASK;
        uint32_t st = atomic_load_explicit(&g_sites[s].state, memory_order_acquire);
        if (st == 2u) {
            if (g_sites[s].site_id == site_id && g_sites[s].op_kind == op_kind) {
                return &g_sites[s];
            }
            continue;
        }
        if (st == 0u) {
            uint32_t expected = 0u;
            if (atomic_compare_exchange_strong_explicit(
                    &g_sites[s].state, &expected, 1u,
                    memory_order_acq_rel, memory_order_acquire)) {
                g_sites[s].site_id = site_id;
                g_sites[s].op_kind = op_kind;
                atomic_store_explicit(&g_sites[s].state, 2u, memory_order_release);
                return &g_sites[s];
            }
        }
        while (atomic_load_explicit(&g_sites[s].state, memory_order_acquire) == 1u) {
            sched_yield();
        }
        if (atomic_load_explicit(&g_sites[s].state, memory_order_acquire) == 2u &&
            g_sites[s].site_id == site_id && g_sites[s].op_kind == op_kind) {
            return &g_sites[s];
        }
    }
    atomic_fetch_add_explicit(&g_site_dropped, 1, memory_order_relaxed);
    return NULL;
}

static inline uint32_t pion_prof_active(void) {
    return __atomic_load_n(&pion_prof_active_modes, __ATOMIC_RELAXED);
}

void *pion_prof_alloc_site(uint32_t payload_size, uint16_t type_tag,
                           void (*drop_fn)(void *), uint64_t site_id) {
    if ((pion_prof_active() & PION_PROF_ALLOC) == 0u) return pion_alloc(payload_size, type_tag, drop_fn);
    tls_prof_site_id = site_id;
    void *r = pion_alloc(payload_size, type_tag, drop_fn);
    tls_prof_site_id = 0ULL;
    return r;
}

void *pion_prof_alloc_uninit_site(uint32_t payload_size, uint16_t type_tag,
                                  void (*drop_fn)(void *), uint64_t site_id) {
    if ((pion_prof_active() & PION_PROF_ALLOC) == 0u) {
        return pion_alloc_uninit(payload_size, type_tag, drop_fn);
    }
    tls_prof_site_id = site_id;
    void *r = pion_alloc_uninit(payload_size, type_tag, drop_fn);
    tls_prof_site_id = 0ULL;
    return r;
}

void pion_prof_rc_inc_site(void *obj, uint64_t site_id) {
    if ((pion_prof_active() & PION_PROF_RC) == 0u) {
        pion_rc_inc(obj);
        return;
    }
    tls_prof_site_id = site_id;
    pion_rc_inc(obj);
    tls_prof_site_id = 0ULL;
}

void pion_prof_rc_dec_site(void *obj, uint64_t site_id) {
    if ((pion_prof_active() & PION_PROF_RC) == 0u) {
        pion_rc_dec(obj);
        return;
    }
    tls_prof_site_id = site_id;
    pion_rc_dec(obj);
    tls_prof_site_id = 0ULL;
}

/* ============================================================================
 * Stack Aggregation Table
 * ============================================================================ */

static uint64_t pion_prof_stack_hash(uint32_t kind, uint16_t tag_id,
                                     const uintptr_t *frames, uint16_t depth) {
    uint64_t h = pion_prof_mix64(((uint64_t)kind << 32) | (uint64_t)tag_id);
    for (uint16_t i = 0; i < depth; i++) {
        h = pion_prof_mix64(h ^ (uint64_t)frames[i]);
    }
    return h ? h : 1ULL;
}

static void pion_prof_stack_rehash_locked(size_t new_bcap) {
    uint32_t *nb = (uint32_t *)calloc(new_bcap, sizeof(uint32_t));
    if (!nb) return;
    size_t mask = new_bcap - 1u;
    for (uint32_t i = 0; i < g_stacks_len; i++) {
        size_t idx = (size_t)g_stacks[i].hash & mask;
        while (nb[idx] != 0u) idx = (idx + 1u) & mask;
        nb[idx] = i + 1u;
    }
    free(g_stack_buckets);
    g_stack_buckets = nb;
    g_stack_bucket_cap = new_bcap;
}

/* Folds directly repeated blocks of 1..PION_PROF_FOLD_MAX_PERIOD frames to
 * one copy, in place, until nothing changes: [A,A,A] -> [A], [A,B,A,B] ->
 * [A,B], [X,A,B,C,A,B,C,Y] -> [X,A,B,C,Y]. Recursion (direct or mutual) then
 * maps every depth to one stack instead of one stack per depth. Each pass is
 * O(depth * period) with no allocation; the first copy of a block is kept,
 * and frames that do not repeat back to back are never removed. */
uint16_t pion_prof_fold_cycles_for_test(uintptr_t *frames, uint16_t depth);
static uint16_t pion_prof_fold_cycles(uintptr_t *frames, uint16_t depth) {
    int changed = 1;
    while (changed) {
        changed = 0;
        for (uint16_t p = 1; p <= PION_PROF_FOLD_MAX_PERIOD; p++) {
            if (depth < 2u * p) break;
            uint16_t w = 0;
            uint16_t r = 0;
            while (r < depth) {
                /* frames[w - p, w) is kept output; frames[r, r + p) unread (w <= r). */
                if (w >= p && r + p <= depth &&
                    memcmp(&frames[w - p], &frames[r], (size_t)p * sizeof(uintptr_t)) == 0) {
                    r = (uint16_t)(r + p);
                    changed = 1;
                    continue;
                }
                frames[w++] = frames[r++];
            }
            depth = w;
        }
    }
    return depth;
}

uint16_t pion_prof_fold_cycles_for_test(uintptr_t *frames, uint16_t depth) {
    return pion_prof_fold_cycles(frames, depth);
}

/* Returns 1-based stack_id, or 0 if dropped/OOM. `frames` is the caller's
 * scratch copy (never the SIGPROF path): recursion is folded in place. */
static uint32_t pion_prof_record_stack(uint32_t kind, uint16_t tag_id,
                                       uint64_t add_count, uint64_t add_bytes,
                                       uintptr_t *frames, uint16_t depth) {
    depth = pion_prof_fold_cycles(frames, depth);
    uint64_t h = pion_prof_stack_hash(kind, tag_id, frames, depth);
    uint32_t stack_id = 0;
    pthread_mutex_lock(&g_stack_mu);
    if (g_stack_bucket_cap == 0) {
        pion_prof_stack_rehash_locked(1024u);
    } else if ((size_t)(g_stacks_len + 1u) * 10u >= g_stack_bucket_cap * 7u) {
        pion_prof_stack_rehash_locked(g_stack_bucket_cap * 2u);
    }
    if (g_stack_bucket_cap > 0) {
        size_t mask = g_stack_bucket_cap - 1u;
        size_t idx = (size_t)h & mask;
        int handled = 0;
        for (size_t step = 0; step < g_stack_bucket_cap; step++) {
            uint32_t id = g_stack_buckets[idx];
            if (id == 0u) {
                if (g_stacks_len >= g_max_stacks) {
                    if (kind == PION_STACK_RC || kind == PION_STACK_RC_RT) {
                        atomic_fetch_add_explicit(&g_dropped_rc, 1, memory_order_relaxed);
                    } else {
                        atomic_fetch_add_explicit(&g_dropped_alloc, 1, memory_order_relaxed);
                    }
                    handled = 1;
                    break;
                }
                if (g_stacks_len == g_stacks_cap) {
                    uint32_t ncap = g_stacks_cap ? g_stacks_cap * 2u : 512u;
                    if (ncap > g_max_stacks) ncap = g_max_stacks;
                    PionProfStackEntry *ns = (PionProfStackEntry *)realloc(
                        g_stacks, (size_t)ncap * sizeof(PionProfStackEntry));
                    if (!ns) break;
                    g_stacks = ns;
                    g_stacks_cap = ncap;
                }
                if (g_stack_frames_cap - g_stack_frames_len < (uint32_t)depth) {
                    uint32_t fcap = g_stack_frames_cap ? g_stack_frames_cap : 8192u;
                    while (fcap - g_stack_frames_len < (uint32_t)depth) fcap *= 2u;
                    uintptr_t *nf = (uintptr_t *)realloc(g_stack_frames,
                                                         (size_t)fcap * sizeof(uintptr_t));
                    if (!nf) break;
                    g_stack_frames = nf;
                    g_stack_frames_cap = fcap;
                }
                PionProfStackEntry *e = &g_stacks[g_stacks_len];
                e->hash = h;
                e->kind = kind;
                e->tag_id = tag_id;
                e->depth = depth;
                e->frame_off = g_stack_frames_len;
                e->count = add_count;
                e->bytes = add_bytes;
                if (depth > 0) {
                    memcpy(&g_stack_frames[g_stack_frames_len], frames,
                           (size_t)depth * sizeof(uintptr_t));
                }
                g_stack_frames_len += (uint32_t)depth;
                stack_id = ++g_stacks_len;
                g_stack_buckets[idx] = stack_id;
                handled = 1;
                break;
            }
            PionProfStackEntry *e = &g_stacks[id - 1u];
            if (e->hash == h && e->kind == kind && e->tag_id == tag_id &&
                e->depth == depth &&
                (depth == 0 ||
                 memcmp(&g_stack_frames[e->frame_off], frames, (size_t)depth * sizeof(uintptr_t)) == 0)) {
                e->count += add_count;
                e->bytes += add_bytes;
                stack_id = id;
                handled = 1;
                break;
            }
            idx = (idx + 1u) & mask;
        }
        if (!handled) {
            if (kind == PION_STACK_RC || kind == PION_STACK_RC_RT) {
                atomic_fetch_add_explicit(&g_dropped_rc, 1, memory_order_relaxed);
            } else {
                atomic_fetch_add_explicit(&g_dropped_alloc, 1, memory_order_relaxed);
            }
        }
    } else {
        if (kind == PION_STACK_RC || kind == PION_STACK_RC_RT) {
            atomic_fetch_add_explicit(&g_dropped_rc, 1, memory_order_relaxed);
        } else {
            atomic_fetch_add_explicit(&g_dropped_alloc, 1, memory_order_relaxed);
        }
    }
    pthread_mutex_unlock(&g_stack_mu);
    return stack_id;
}

/* ============================================================================
 * Retained Live-Object Table (PION_PROF_RETAINED=1)
 * ============================================================================ */

static void pion_prof_retained_grow_locked(size_t new_cap) {
    PionProfRetainedSlot *nt = (PionProfRetainedSlot *)calloc(new_cap, sizeof(PionProfRetainedSlot));
    if (!nt) return;
    size_t mask = new_cap - 1u;
    for (size_t i = 0; i < g_retained_cap; i++) {
        if (g_retained_tab[i].state == 1u) {
            size_t idx = (size_t)pion_prof_mix64((uint64_t)(uintptr_t)g_retained_tab[i].ptr) & mask;
            while (nt[idx].state == 1u) idx = (idx + 1u) & mask;
            nt[idx] = g_retained_tab[i];
        }
    }
    free(g_retained_tab);
    g_retained_tab = nt;
    g_retained_cap = new_cap;
    g_retained_used = g_retained_len;
}

static void pion_prof_retained_put_locked(void *ptr, size_t size, uint16_t tag_id, uint32_t stack_id) {
    if (g_retained_len >= PION_PROF_MAX_RETAINED) {
        atomic_store_explicit(&g_retained_truncated, 1, memory_order_relaxed);
        return;
    }
    if (g_retained_cap == 0) {
        pion_prof_retained_grow_locked(1024u);
    } else if ((g_retained_used + 1u) * 10u >= g_retained_cap * 7u) {
        size_t ncap = (g_retained_len * 2u >= g_retained_cap) ? g_retained_cap * 2u : g_retained_cap;
        pion_prof_retained_grow_locked(ncap);
    }
    if (g_retained_cap > 0) {
        size_t mask = g_retained_cap - 1u;
        size_t idx = (size_t)pion_prof_mix64((uint64_t)(uintptr_t)ptr) & mask;
        size_t first_tomb = SIZE_MAX;
        int inserted = 0;
        for (size_t step = 0; step < g_retained_cap; step++) {
            uint8_t st = g_retained_tab[idx].state;
            if (st == 0u) {
                size_t dst = (first_tomb != SIZE_MAX) ? first_tomb : idx;
                if (first_tomb == SIZE_MAX) g_retained_used++;
                g_retained_tab[dst].ptr = ptr;
                g_retained_tab[dst].size = size;
                g_retained_tab[dst].tag_id = tag_id;
                g_retained_tab[dst].stack_id = stack_id;
                g_retained_tab[dst].state = 1u;
                g_retained_len++;
                inserted = 1;
                break;
            }
            if (st == 1u && g_retained_tab[idx].ptr == ptr) {
                g_retained_tab[idx].size = size;
                g_retained_tab[idx].tag_id = tag_id;
                g_retained_tab[idx].stack_id = stack_id;
                inserted = 1;
                break;
            }
            if (st == 2u && first_tomb == SIZE_MAX) {
                first_tomb = idx;
            }
            idx = (idx + 1u) & mask;
        }
        if (!inserted) {
            if (first_tomb != SIZE_MAX) {
                g_retained_tab[first_tomb].ptr = ptr;
                g_retained_tab[first_tomb].size = size;
                g_retained_tab[first_tomb].tag_id = tag_id;
                g_retained_tab[first_tomb].stack_id = stack_id;
                g_retained_tab[first_tomb].state = 1u;
                g_retained_len++;
            } else {
                atomic_store_explicit(&g_retained_truncated, 1, memory_order_relaxed);
            }
        }
    } else {
        atomic_store_explicit(&g_retained_truncated, 1, memory_order_relaxed);
    }
}

static int pion_prof_retained_del_locked(void *ptr) {
    if (g_retained_cap > 0) {
        size_t mask = g_retained_cap - 1u;
        size_t idx = (size_t)pion_prof_mix64((uint64_t)(uintptr_t)ptr) & mask;
        for (size_t step = 0; step < g_retained_cap; step++) {
            uint8_t st = g_retained_tab[idx].state;
            if (st == 0u) break;
            if (st == 1u && g_retained_tab[idx].ptr == ptr) {
                g_retained_tab[idx].state = 2u;
                g_retained_tab[idx].ptr = NULL;
                g_retained_len--;
                return 1;
            }
            idx = (idx + 1u) & mask;
        }
    }
    return 0;
}

/* ============================================================================
 * Runtime Hooks
 * ============================================================================ */

static inline int pion_prof_should_record(uint32_t mode_bit) {
    return atomic_load_explicit(&g_enabled, memory_order_acquire) &&
           !atomic_load_explicit(&g_paused, memory_order_acquire) &&
           (g_modes & mode_bit) != 0 &&
           !tls_prof_in_hook;
}

void pion_prof_on_reserved_add(size_t bytes) {
    if (!atomic_load_explicit(&g_enabled, memory_order_acquire) || g_modes == 0 || tls_prof_in_hook) return;
    uint64_t cur = atomic_fetch_add_explicit(&g_reserved_bytes, (uint64_t)bytes, memory_order_relaxed) + (uint64_t)bytes;
    uint64_t peak = atomic_load_explicit(&g_peak_reserved_bytes, memory_order_relaxed);
    while (cur > peak) {
        if (atomic_compare_exchange_weak_explicit(&g_peak_reserved_bytes, &peak, cur,
                                                  memory_order_relaxed, memory_order_relaxed)) {
            break;
        }
    }
}

void pion_prof_on_reserved_sub(size_t bytes) {
    if (!atomic_load_explicit(&g_enabled, memory_order_acquire) || g_modes == 0 || tls_prof_in_hook) return;
    uint64_t cur = atomic_load_explicit(&g_reserved_bytes, memory_order_relaxed);
    for (;;) {
        uint64_t next = (cur >= (uint64_t)bytes) ? (cur - (uint64_t)bytes) : 0ULL;
        if (atomic_compare_exchange_weak_explicit(&g_reserved_bytes, &cur, next,
                                                  memory_order_relaxed, memory_order_relaxed)) {
            break;
        }
    }
}

void pion_prof_on_alloc(void *obj, uint32_t payload_size, size_t alloc_bytes,
                        uint16_t type_tag, void *drop_fn, int is_large) {
    (void)payload_size;
    if (!is_large) tls_hook_entries[0]++;
    /* Only a large block is tracked outside alloc mode (its reserved bytes). */
    if (!is_large && (pion_prof_active() & PION_PROF_ALLOC) == 0u) return;
    if (!atomic_load_explicit(&g_enabled, memory_order_acquire) || g_modes == 0 || tls_prof_in_hook) return;
    uint64_t prof_sid = tls_prof_site_id;
    tls_prof_site_id = 0ULL;
    tls_prof_in_hook = 1;
    if (is_large) {
        pion_prof_large_put(obj, alloc_bytes);
    }
    /* Full retained mode (1) updates counters and the live table under one
     * lock. Sampled mode (2) takes the lock only to add a sampled object. */
    int retained = g_retained_enabled == 1 && (g_modes & PION_PROF_ALLOC);
    if (retained) pthread_mutex_lock(&g_retained_mu);
    if (!atomic_load_explicit(&g_paused, memory_order_acquire) && (g_modes & PION_PROF_ALLOC)) {
        uint16_t tid = (type_tag < PION_PROF_MAX_TAGS) ? type_tag : 0u;
        atomic_fetch_add_explicit(&g_tags[tid].alloc_count, 1, memory_order_relaxed);
        atomic_fetch_add_explicit(&g_tags[tid].alloc_bytes, (uint64_t)alloc_bytes, memory_order_relaxed);

        PionProfTypeSlot *ts = pion_prof_type_slot(type_tag, (uintptr_t)drop_fn);
        if (ts) {
            atomic_fetch_add_explicit(&ts->alloc_count, 1, memory_order_relaxed);
            atomic_fetch_add_explicit(&ts->alloc_bytes, (uint64_t)alloc_bytes, memory_order_relaxed);
        }
        if (prof_sid != 0ULL) {
            PionProfSiteSlot *ss = pion_prof_site_slot(prof_sid, PION_PROF_SITE_ALLOC);
            if (ss) {
                atomic_fetch_add_explicit(&ss->count, 1, memory_order_relaxed);
                atomic_fetch_add_explicit(&ss->bytes, (uint64_t)alloc_bytes, memory_order_relaxed);
            }
        }

        uint32_t stack_id = 0;
        uint64_t seq = atomic_fetch_add_explicit(&g_alloc_seq, 1, memory_order_relaxed);
        if (!g_counters_only && (g_sample_rate <= 1 || (seq % g_sample_rate) == 0)) {
            uintptr_t frames[PION_PROF_MAX_FRAMES];
            uint16_t depth = pion_prof_capture_stack(frames, PION_PROF_MAX_FRAMES, 1,
                                                 &g_alloc_not_whole);
            uint32_t kind = prof_sid != 0ULL ? PION_STACK_ALLOC : PION_STACK_ALLOC_RT;
            if (g_retained_enabled == 2) {
                /* Record the stack and add the object under one g_retained_mu
                 * hold (g_retained_mu -> g_stack_mu, as in reset): a reset in
                 * between would leave a stale stack_id in the cleared table. */
                pthread_mutex_lock(&g_retained_mu);
                if (!atomic_load_explicit(&g_paused, memory_order_acquire)) {
                    stack_id = pion_prof_record_stack(kind, tid, 1, (uint64_t)alloc_bytes, frames, depth);
                    if (stack_id != 0u) pion_prof_retained_put_locked(obj, alloc_bytes, tid, stack_id);
                }
                pthread_mutex_unlock(&g_retained_mu);
            } else {
                stack_id = pion_prof_record_stack(kind, tid, 1, (uint64_t)alloc_bytes, frames, depth);
            }
        }
        if (retained) pion_prof_retained_put_locked(obj, alloc_bytes, tid, stack_id);
    }
    if (retained) pthread_mutex_unlock(&g_retained_mu);
    tls_prof_in_hook = 0;
}

void pion_prof_on_retire(void *obj, size_t alloc_bytes, uint16_t type_tag,
                         void *drop_fn, int is_large) {
    if (!is_large) tls_hook_entries[1]++;
    if (!is_large && (pion_prof_active() & PION_PROF_ALLOC) == 0u) return;
    if (!atomic_load_explicit(&g_enabled, memory_order_acquire) || g_modes == 0 || tls_prof_in_hook) return;
    tls_prof_in_hook = 1;
    if (is_large) {
        size_t tracked = pion_prof_large_take(obj);
        if (tracked > 0) alloc_bytes = tracked;
        /* is_large == 2: a large-VM block, whose reserved bytes the runtime
         * takes off when it unmaps the block (it may stay cached). */
        if (tracked > 0 && is_large == 1) {
            uint64_t cur = atomic_load_explicit(&g_reserved_bytes, memory_order_relaxed);
            for (;;) {
                uint64_t next = (cur >= (uint64_t)tracked) ? (cur - (uint64_t)tracked) : 0ULL;
                if (atomic_compare_exchange_weak_explicit(&g_reserved_bytes, &cur, next,
                                                          memory_order_relaxed, memory_order_relaxed)) {
                    break;
                }
            }
        }
    }
    int retained = g_retained_enabled == 1 && (g_modes & PION_PROF_ALLOC);
    /* Sampled mode: only sampled objects are in the live table, so the
     * counters cannot follow it. A free counts as without the table, and a
     * sampled object leaving the table counts even during a pause (as its
     * table entry does). */
    int in_sampled = 0;
    if (g_retained_enabled == 2 && (g_modes & PION_PROF_ALLOC)) {
        pthread_mutex_lock(&g_retained_mu);
        in_sampled = pion_prof_retained_del_locked(obj);
        pthread_mutex_unlock(&g_retained_mu);
    }
    if (retained) pthread_mutex_lock(&g_retained_mu);
    /* In retained mode a retirement belongs to the same cohort as its
     * allocation, even during a pause. Ignore frees of objects allocated
     * outside this cohort (including objects allocated before a reset). */
    if ((g_modes & PION_PROF_ALLOC) &&
        (retained ? pion_prof_retained_del_locked(obj)
                  : (in_sampled || !atomic_load_explicit(&g_paused, memory_order_acquire)))) {
        uint16_t tid = (type_tag < PION_PROF_MAX_TAGS) ? type_tag : 0u;
        atomic_fetch_add_explicit(&g_tags[tid].free_count, 1, memory_order_relaxed);
        atomic_fetch_add_explicit(&g_tags[tid].free_bytes, (uint64_t)alloc_bytes, memory_order_relaxed);

        PionProfTypeSlot *ts = pion_prof_type_slot(type_tag, (uintptr_t)drop_fn);
        if (ts) {
            atomic_fetch_add_explicit(&ts->free_count, 1, memory_order_relaxed);
            atomic_fetch_add_explicit(&ts->free_bytes, (uint64_t)alloc_bytes, memory_order_relaxed);
        }
    }
    if (retained) pthread_mutex_unlock(&g_retained_mu);
    tls_prof_in_hook = 0;
}

void pion_prof_on_backing_alloc(void *ptr, size_t bytes) {
    (void)ptr;
    tls_hook_entries[2]++;
    if (!pion_prof_should_record(PION_PROF_ALLOC)) return;
    tls_prof_in_hook = 1;
    atomic_fetch_add_explicit(&g_backing_alloc_count, 1, memory_order_relaxed);
    atomic_fetch_add_explicit(&g_backing_alloc_bytes, (uint64_t)bytes, memory_order_relaxed);
    uint64_t seq = atomic_fetch_add_explicit(&g_backing_seq, 1, memory_order_relaxed);
    if (!g_counters_only && (g_sample_rate <= 1 || (seq % g_sample_rate) == 0)) {
        uintptr_t frames[PION_PROF_MAX_FRAMES];
        uint16_t depth = pion_prof_capture_stack(frames, PION_PROF_MAX_FRAMES, 1,
                                                 &g_alloc_not_whole);
        (void)pion_prof_record_stack(PION_STACK_BACKING, 0u, 1, (uint64_t)bytes, frames, depth);
    }
    tls_prof_in_hook = 0;
}

void pion_prof_on_backing_free(void *ptr, size_t bytes) {
    (void)ptr;
    tls_hook_entries[2]++;
    if (!pion_prof_should_record(PION_PROF_ALLOC)) return;
    atomic_fetch_add_explicit(&g_backing_free_bytes, (uint64_t)bytes, memory_order_relaxed);
}

void pion_prof_on_backing_realloc(int had_old, size_t old_bytes,
                                  void *new_ptr, size_t new_bytes) {
    (void)new_ptr;
    if (!atomic_load_explicit(&g_enabled, memory_order_acquire) || tls_prof_in_hook) return;
    if (!had_old) {
        pion_prof_on_reserved_add(new_bytes);
    } else if (new_bytes > old_bytes) {
        pion_prof_on_reserved_add(new_bytes - old_bytes);
    } else if (old_bytes > new_bytes) {
        pion_prof_on_reserved_sub(old_bytes - new_bytes);
    }
    if (!pion_prof_should_record(PION_PROF_ALLOC)) return;
    tls_prof_in_hook = 1;
    if (had_old && old_bytes > 0) {
        atomic_fetch_add_explicit(&g_backing_free_bytes, (uint64_t)old_bytes, memory_order_relaxed);
    }
    atomic_fetch_add_explicit(&g_backing_alloc_count, 1, memory_order_relaxed);
    atomic_fetch_add_explicit(&g_backing_alloc_bytes, (uint64_t)new_bytes, memory_order_relaxed);
    uint64_t seq = atomic_fetch_add_explicit(&g_backing_seq, 1, memory_order_relaxed);
    if (!g_counters_only && (g_sample_rate <= 1 || (seq % g_sample_rate) == 0)) {
        uintptr_t frames[PION_PROF_MAX_FRAMES];
        uint16_t depth = pion_prof_capture_stack(frames, PION_PROF_MAX_FRAMES, 1,
                                                 &g_alloc_not_whole);
        (void)pion_prof_record_stack(PION_STACK_BACKING, 0u, 1, (uint64_t)new_bytes, frames, depth);
    }
    tls_prof_in_hook = 0;
}

void pion_prof_on_rc_inc(uint16_t type_tag, int is_atomic, int is_immortal) {
    tls_hook_entries[3]++;
    uint64_t prof_sid = tls_prof_site_id;
    tls_prof_site_id = 0ULL;
    if (!pion_prof_should_record(PION_PROF_RC)) return;
    uint16_t tid = (type_tag < PION_PROF_MAX_TAGS) ? type_tag : 0u;
    if (is_immortal) {
        atomic_fetch_add_explicit(&g_tags[tid].rc_immortal, 1, memory_order_relaxed);
        return;
    }
    if (is_atomic) {
        atomic_fetch_add_explicit(&g_tags[tid].rc_atomic_inc, 1, memory_order_relaxed);
    } else {
        atomic_fetch_add_explicit(&g_tags[tid].rc_inc, 1, memory_order_relaxed);
    }
    if (prof_sid != 0ULL) {
        PionProfSiteSlot *ss = pion_prof_site_slot(prof_sid, PION_PROF_SITE_RC_INC);
        if (ss) {
            atomic_fetch_add_explicit(&ss->count, 1, memory_order_relaxed);
        }
    }
    tls_prof_in_hook = 1;
    uint64_t seq = atomic_fetch_add_explicit(&g_rc_seq, 1, memory_order_relaxed);
    if (!g_counters_only && (g_sample_rate <= 1 || (seq % g_sample_rate) == 0)) {
        uintptr_t frames[PION_PROF_MAX_FRAMES];
        uint16_t depth = pion_prof_capture_stack(frames, PION_PROF_MAX_FRAMES, 1,
                                                 &g_rc_not_whole);
        (void)pion_prof_record_stack(prof_sid != 0ULL ? PION_STACK_RC : PION_STACK_RC_RT,
                                     tid, 1, 0, frames, depth);
    }
    tls_prof_in_hook = 0;
}

void pion_prof_on_rc_dec(uint16_t type_tag, int is_atomic, int is_immortal) {
    tls_hook_entries[3]++;
    uint64_t prof_sid = tls_prof_site_id;
    tls_prof_site_id = 0ULL;
    if (!pion_prof_should_record(PION_PROF_RC)) return;
    uint16_t tid = (type_tag < PION_PROF_MAX_TAGS) ? type_tag : 0u;
    if (is_immortal) {
        atomic_fetch_add_explicit(&g_tags[tid].rc_immortal, 1, memory_order_relaxed);
        return;
    }
    if (is_atomic) {
        atomic_fetch_add_explicit(&g_tags[tid].rc_atomic_dec, 1, memory_order_relaxed);
    } else {
        atomic_fetch_add_explicit(&g_tags[tid].rc_dec, 1, memory_order_relaxed);
    }
    if (prof_sid != 0ULL) {
        PionProfSiteSlot *ss = pion_prof_site_slot(prof_sid, PION_PROF_SITE_RC_DEC);
        if (ss) {
            atomic_fetch_add_explicit(&ss->count, 1, memory_order_relaxed);
        }
    }
    tls_prof_in_hook = 1;
    uint64_t seq = atomic_fetch_add_explicit(&g_rc_seq, 1, memory_order_relaxed);
    if (!g_counters_only && (g_sample_rate <= 1 || (seq % g_sample_rate) == 0)) {
        uintptr_t frames[PION_PROF_MAX_FRAMES];
        uint16_t depth = pion_prof_capture_stack(frames, PION_PROF_MAX_FRAMES, 1,
                                                 &g_rc_not_whole);
        (void)pion_prof_record_stack(prof_sid != 0ULL ? PION_STACK_RC : PION_STACK_RC_RT,
                                     tid, 1, 0, frames, depth);
    }
    tls_prof_in_hook = 0;
}

void pion_prof_on_rc_destroy(uint16_t type_tag) {
    tls_hook_entries[3]++;
    if (!pion_prof_should_record(PION_PROF_RC)) return;
    uint16_t tid = (type_tag < PION_PROF_MAX_TAGS) ? type_tag : 0u;
    atomic_fetch_add_explicit(&g_tags[tid].rc_destroy, 1, memory_order_relaxed);
}

void pion_prof_on_rc_freeze(uint16_t type_tag, int is_immortal) {
    tls_hook_entries[3]++;
    if (!pion_prof_should_record(PION_PROF_RC)) return;
    uint16_t tid = (type_tag < PION_PROF_MAX_TAGS) ? type_tag : 0u;
    if (is_immortal) {
        atomic_fetch_add_explicit(&g_tags[tid].rc_immortal, 1, memory_order_relaxed);
    }
}

/* ============================================================================
 * Lifecycle: Init, Pause, Resume, Reset, Flush
 * ============================================================================ */

/* The timer lock protects only the wait and shutdown. Never hold it
 * while taking g_ctrl_mu or joining the worker. */
static pthread_mutex_t g_snap_mu = PTHREAD_MUTEX_INITIALIZER;
#if !defined(__APPLE__) && defined(CLOCK_MONOTONIC)
static pthread_cond_t g_snap_cv;
static clockid_t g_snap_clock = CLOCK_REALTIME;
#else
static pthread_cond_t g_snap_cv = PTHREAD_COND_INITIALIZER;
#endif
static pthread_t g_snap_thread;
static pid_t g_snap_pid;
static int g_snap_sec;
static int g_snap_started;
static int g_snap_stop;

static void *pion_prof_snap_worker(void *arg) {
    (void)arg;
    sigset_t mask;
    sigemptyset(&mask);
    sigaddset(&mask, SIGPROF);
    pthread_sigmask(SIG_BLOCK, &mask, NULL);
#if defined(__APPLE__)
    atomic_store_explicit(&g_snap_port, pthread_mach_thread_np(pthread_self()), memory_order_relaxed);
#endif

    pthread_mutex_lock(&g_snap_mu);
    while (!g_snap_stop) {
#if defined(__APPLE__)
        uint64_t end_us = pion_prof_now_wall_us() + (uint64_t)g_snap_sec * 1000000ULL;
        int rc = 0;
        while (!g_snap_stop && rc == 0) {
            uint64_t now_us = pion_prof_now_wall_us();
            if (now_us >= end_us) {
                rc = ETIMEDOUT;
                break;
            }
            uint64_t rem_us = end_us - now_us;
            struct timespec rel = {(time_t)(rem_us / 1000000ULL), (long)(rem_us % 1000000ULL) * 1000L};
            rc = pthread_cond_timedwait_relative_np(&g_snap_cv, &g_snap_mu, &rel);
        }
#else
        struct timespec deadline;
#if defined(CLOCK_MONOTONIC)
        if (clock_gettime(g_snap_clock, &deadline) != 0) break;
#else
        if (clock_gettime(CLOCK_REALTIME, &deadline) != 0) break;
#endif
        deadline.tv_sec += g_snap_sec;
        int rc = 0;
        while (!g_snap_stop && rc == 0)
            rc = pthread_cond_timedwait(&g_snap_cv, &g_snap_mu, &deadline);
#endif
        if (g_snap_stop || rc != ETIMEDOUT) break;
        pthread_mutex_unlock(&g_snap_mu);
        (void)pion_prof_snapshot(NULL);
        pthread_mutex_lock(&g_snap_mu);
    }
    pthread_mutex_unlock(&g_snap_mu);
    return NULL;
}

static void pion_prof_snap_shutdown(void) {
    /* A fork child inherits neither the worker nor a usable timer lock. */
    if (!g_snap_sec || getpid() != g_snap_pid) return;
    pthread_mutex_lock(&g_snap_mu);
    int join = g_snap_started;
    g_snap_started = 0;
    g_snap_stop = 1;
    pthread_cond_broadcast(&g_snap_cv);
    pthread_mutex_unlock(&g_snap_mu);
    if (join) pthread_join(g_snap_thread, NULL);
}

static void pion_prof_atexit_cb(void) {
    pion_prof_flush();
}

/* The decimal number `s` begins with, INT64_MAX if it is larger; `*end` (may be NULL)
 * gets what follows it. No strtol: with _GNU_SOURCE the headers of glibc 2.38 and later
 * turn that into __isoc23_strtol, and what was built with them does not link or start
 * where glibc is older. */
static int64_t pion_prof_number(const char *s, const char **end) {
    int64_t n = 0;
    for (; *s >= '0' && *s <= '9'; s++) {
        int digit = *s - '0';
        n = n > (INT64_MAX - digit) / 10 ? INT64_MAX : n * 10 + digit;
    }
    if (end) *end = s;
    return n;
}

__attribute__((constructor))
void pion_prof_init(void) {
    int expected = 0;
    if (!atomic_compare_exchange_strong_explicit(&g_init_done, &expected, 1,
                                                 memory_order_acq_rel, memory_order_acquire)) {
        /* From main (pion_world_init). The first call came from what runs the
         * constructors: a walk ended there with another return address. */
        if (tls_stacks.ready && pion_prof_is_own(tls_stacks.on.hi)) pion_prof_on_own_stack();
        return;
    }
    tls_prof_in_hook = 1;
    const char *out = getenv("PION_PROF_OUT");
    const char *modes_s = getenv("PION_PROF_MODES");
    const char *hz_s = getenv("PION_PROF_HZ");
    const char *sr_s = getenv("PION_PROF_SAMPLE_RATE");
    const char *ret_s = getenv("PION_PROF_RETAINED");
    const char *inh_s = getenv("PION_PROF_INHERIT");
    const char *ms_s = getenv("PION_PROF_MAX_STACKS");

    int inherit = (inh_s && strcmp(inh_s, "1") == 0);
    char expanded[PION_PROF_PATH_CAP];
    int have_out = out && strlen(out) < sizeof(g_out_template) &&
                   pion_prof_expand_out_path(out, expanded, sizeof(expanded), (unsigned long)getpid());
    int have_modes_only = (!out || out[0] == '\0') && modes_s && modes_s[0] != '\0';
    int counters_only = 0;
    if (have_out) {
        g_counters_only = 0;
        strcpy(g_out_template, out);
        const char *sec = getenv("PION_PROF_SNAPSHOT_SEC");
        if (sec && *sec) {
            const char *end;
            int64_t n = pion_prof_number(sec, &end);
            if (*end == '\0') g_snap_sec = n > 86400 ? 86400 : (int)n;
        }
        uint32_t modes = PION_PROF_CPU | PION_PROF_ALLOC;
        if (modes_s && modes_s[0] != '\0') {
            const char *end;
            int64_t m = pion_prof_number(modes_s, &end);
            if (*end == '\0' && m <= PION_PROF_ALL) modes = (uint32_t)m;
        }
        g_modes = modes;
        if (hz_s && hz_s[0] != '\0') {
            int64_t h = pion_prof_number(hz_s, NULL);
            if (h >= 10 && h <= 10000) g_hz = (uint32_t)h;
        }
        if (sr_s && sr_s[0] != '\0') {
            int64_t sr = pion_prof_number(sr_s, NULL);
            if (sr >= 1) g_sample_rate = (uint64_t)sr;
        }
        g_retained_enabled = !ret_s ? 0
                           : strcmp(ret_s, "1") == 0 ? 1
                           : strcmp(ret_s, "sampled") == 0 ? 2 : 0;
        if (ms_s && *ms_s && strlen(ms_s) <= 10) {
            const char *end;
            int64_t n = pion_prof_number(ms_s, &end);
            if (*end == '\0')
                g_max_stacks = n < PION_PROF_MAX_STACKS_MIN ? PION_PROF_MAX_STACKS_MIN
                             : n > PION_PROF_MAX_STACKS_MAX ? PION_PROF_MAX_STACKS_MAX
                             : (uint32_t)n;
        }
    } else if (have_modes_only) {
        const char *end;
        int64_t m = pion_prof_number(modes_s, &end);
        if (*end == '\0' && m > PION_PROF_NONE && m <= PION_PROF_ALL &&
            ((uint32_t)m & (PION_PROF_ALLOC | PION_PROF_RC)) != 0u) {
            g_out_template[0] = '\0';
            g_snap_sec = 0;
            g_retained_enabled = 0;
            g_modes = (uint32_t)m & (PION_PROF_ALLOC | PION_PROF_RC);
            g_counters_only = 1;
            counters_only = 1;
        }
    }

    if (!inherit) {
        unsetenv("PION_PROF_OUT");
        unsetenv("PION_PROF_SNAPSHOT_SEC");
        unsetenv("PION_PROF_MODES");
        unsetenv("PION_PROF_HZ");
        unsetenv("PION_PROF_SAMPLE_RATE");
        unsetenv("PION_PROF_RETAINED");
        unsetenv("PION_PROF_MAX_STACKS");
        unsetenv("PION_PROF_INHERIT");
    }

    if (have_out) {
        if (g_modes & PION_PROF_CPU) pion_prof_thread_init();
        pion_prof_hw_init();
        g_wall_start_us = pion_prof_now_wall_us();
        g_cpu_start_us = pion_prof_now_cpu_us();
        atomic_store_explicit(&g_paused, 0, memory_order_release);
        atomic_store_explicit(&g_flushed, 0, memory_order_release);
        __atomic_store_n(&pion_prof_active_modes, g_modes, __ATOMIC_RELEASE);
        if (g_snap_sec) {
#if !defined(__APPLE__) && defined(CLOCK_MONOTONIC)
            pthread_condattr_t cattr;
            int cv_ok = 0;
            if (pthread_condattr_init(&cattr) == 0) {
                if (pthread_condattr_setclock(&cattr, CLOCK_MONOTONIC) == 0 &&
                    pthread_cond_init(&g_snap_cv, &cattr) == 0) {
                    g_snap_clock = CLOCK_MONOTONIC;
                    cv_ok = 1;
                }
                pthread_condattr_destroy(&cattr);
            }
            if (!cv_ok) {
                pthread_cond_init(&g_snap_cv, NULL);
                g_snap_clock = CLOCK_REALTIME;
            }
#endif
            g_snap_pid = getpid();
            g_snap_started = pthread_create(&g_snap_thread, NULL, pion_prof_snap_worker, NULL) == 0;
        }
        atomic_store_explicit(&g_enabled, 1, memory_order_release);
        pion_prof_cpu_start();
        atexit(pion_prof_atexit_cb);
    } else if (counters_only) {
        atomic_store_explicit(&g_paused, 0, memory_order_release);
        atomic_store_explicit(&g_flushed, 0, memory_order_release);
        __atomic_store_n(&pion_prof_active_modes, g_modes, __ATOMIC_RELEASE);
        atomic_store_explicit(&g_enabled, 1, memory_order_release);
    }

    tls_prof_in_hook = 0;
}

void pion_prof_pause(void) {
    if (!atomic_load_explicit(&g_enabled, memory_order_acquire)) return;
    pthread_mutex_lock(&g_ctrl_mu);
    if (!atomic_load_explicit(&g_paused, memory_order_acquire)) {
        /* Read the clocks (system calls) while still active: a SIGPROF the
         * kernel has posted but not yet delivered arrives on the way out of
         * a system call and still belongs to the window. */
        uint64_t nw = pion_prof_now_wall_us();
        uint64_t nc = pion_prof_now_cpu_us();
        pion_prof_hw_accum_locked();
        atomic_store_explicit(&g_paused, 1, memory_order_release);
        /* seq_cst store and load (see pion_prof_sigprof_handler): nothing
         * between them is a full barrier now that the timer stays armed. */
        atomic_store_explicit(&g_prof_active, 0, memory_order_seq_cst);
        /* The timer keeps running while paused (those samples are dropped):
         * ITIMER_PROF expiries are only checked on the kernel tick
         * (4 ms at Linux CONFIG_HZ=250) and every setitimer restarts the
         * period, so disarming here and re-arming on resume left windows
         * shorter than a tick (one frame between pause and resume) with
         * almost no samples at all. */
        if (g_cpu_installed) pion_prof_wait_samples();
#if defined(__APPLE__)
        /* No look is being taken: the next one, however soon, starts new counts. */
        atomic_fetch_add_explicit(&g_pauses, 1, memory_order_relaxed);
#endif
        if (nw >= g_wall_start_us) g_wall_accum_us += (nw - g_wall_start_us);
        if (nc >= g_cpu_start_us) g_cpu_accum_us += (nc - g_cpu_start_us);
    }
    pthread_mutex_unlock(&g_ctrl_mu);
}

void pion_prof_resume(void) {
    if (!atomic_load_explicit(&g_enabled, memory_order_acquire)) return;
    pthread_mutex_lock(&g_ctrl_mu);
    if (!g_flush_done && atomic_load_explicit(&g_paused, memory_order_acquire)) {
        pion_prof_hw_restart_locked();
        g_wall_start_us = pion_prof_now_wall_us();
        g_cpu_start_us = pion_prof_now_cpu_us();
        atomic_store_explicit(&g_paused, 0, memory_order_release);
        if (g_cpu_installed) {
            atomic_store_explicit(&g_prof_active, 1, memory_order_release);
        }
    }
    pthread_mutex_unlock(&g_ctrl_mu);
}

void pion_prof_reset(void) {
    if (!atomic_load_explicit(&g_enabled, memory_order_acquire)) return;
    int was_paused = atomic_load_explicit(&g_paused, memory_order_acquire);
    pion_prof_pause();

    pthread_mutex_lock(&g_ctrl_mu);
    tls_prof_in_hook = 1;
    /* Retained alloc/free hooks update counters and the live table together.
     * Keep their lock across the reset, before taking g_stack_mu. */
    pthread_mutex_lock(&g_retained_mu);
    for (uint32_t i = 0; i < PION_PROF_CPU_SLOTS; i++) {
        atomic_store_explicit(&g_cpu_table[i].pc, 0, memory_order_relaxed);
        atomic_store_explicit(&g_cpu_table[i].count, 0, memory_order_relaxed);
    }
    atomic_store_explicit(&g_cpu_dropped, 0, memory_order_relaxed);
    for (uint32_t i = 0; i < PION_PROF_CPU_STACKS; i++) {
        atomic_store_explicit(&g_cpu_stacks[i].state, 0, memory_order_relaxed);
    }
    atomic_store_explicit(&g_cpu_frames_used, 0, memory_order_relaxed);
    atomic_store_explicit(&g_cpu_stack_dropped, 0, memory_order_relaxed);
    PionProfNotWhole *not_whole[] = {&g_cpu_not_whole, &g_alloc_not_whole, &g_rc_not_whole};
    for (int i = 0; i < 3; i++) {
        atomic_store_explicit(&not_whole[i]->truncated, 0, memory_order_relaxed);
        atomic_store_explicit(&not_whole[i]->incomplete, 0, memory_order_relaxed);
    }

    for (uint32_t i = 0; i < PION_PROF_MAX_TAGS; i++) {
        atomic_store_explicit(&g_tags[i].alloc_count, 0, memory_order_relaxed);
        atomic_store_explicit(&g_tags[i].alloc_bytes, 0, memory_order_relaxed);
        atomic_store_explicit(&g_tags[i].free_count, 0, memory_order_relaxed);
        atomic_store_explicit(&g_tags[i].free_bytes, 0, memory_order_relaxed);
        atomic_store_explicit(&g_tags[i].rc_inc, 0, memory_order_relaxed);
        atomic_store_explicit(&g_tags[i].rc_dec, 0, memory_order_relaxed);
        atomic_store_explicit(&g_tags[i].rc_atomic_inc, 0, memory_order_relaxed);
        atomic_store_explicit(&g_tags[i].rc_atomic_dec, 0, memory_order_relaxed);
        atomic_store_explicit(&g_tags[i].rc_destroy, 0, memory_order_relaxed);
        atomic_store_explicit(&g_tags[i].rc_immortal, 0, memory_order_relaxed);
    }
    for (uint32_t i = 0; i < PION_PROF_TYPE_SLOTS; i++) {
        atomic_store_explicit(&g_types[i].alloc_count, 0, memory_order_relaxed);
        atomic_store_explicit(&g_types[i].alloc_bytes, 0, memory_order_relaxed);
        atomic_store_explicit(&g_types[i].free_count, 0, memory_order_relaxed);
        atomic_store_explicit(&g_types[i].free_bytes, 0, memory_order_relaxed);
    }
    for (uint32_t i = 0; i < PION_PROF_SITE_SLOTS; i++) {
        atomic_store_explicit(&g_sites[i].count, 0, memory_order_relaxed);
        atomic_store_explicit(&g_sites[i].bytes, 0, memory_order_relaxed);
    }
    atomic_store_explicit(&g_site_dropped, 0, memory_order_relaxed);
    tls_prof_site_id = 0ULL;

    atomic_store_explicit(&g_backing_alloc_bytes, 0, memory_order_relaxed);
    atomic_store_explicit(&g_backing_alloc_count, 0, memory_order_relaxed);
    atomic_store_explicit(&g_backing_free_bytes, 0, memory_order_relaxed);
    atomic_store_explicit(&g_peak_reserved_bytes,
                          atomic_load_explicit(&g_reserved_bytes, memory_order_relaxed),
                          memory_order_relaxed);
    atomic_store_explicit(&g_alloc_seq, 0, memory_order_relaxed);
    atomic_store_explicit(&g_rc_seq, 0, memory_order_relaxed);
    atomic_store_explicit(&g_backing_seq, 0, memory_order_relaxed);
    atomic_store_explicit(&g_dropped_alloc, 0, memory_order_relaxed);
    atomic_store_explicit(&g_dropped_rc, 0, memory_order_relaxed);
    atomic_store_explicit(&g_retained_truncated, 0, memory_order_relaxed);

    pthread_mutex_lock(&g_stack_mu);
    g_stacks_len = 0;
    g_stack_frames_len = 0;
    if (g_stack_buckets && g_stack_bucket_cap > 0) {
        memset(g_stack_buckets, 0, g_stack_bucket_cap * sizeof(uint32_t));
    }
    pthread_mutex_unlock(&g_stack_mu);

    g_retained_len = 0;
    g_retained_used = 0;
    if (g_retained_tab && g_retained_cap > 0) {
        memset(g_retained_tab, 0, g_retained_cap * sizeof(PionProfRetainedSlot));
    }
    pthread_mutex_unlock(&g_retained_mu);

    g_wall_accum_us = 0;
    g_cpu_accum_us = 0;
    g_hw_inst_accum = 0;
    g_hw_cyc_accum = 0;
    pion_prof_hw_restart_locked();
    g_wall_start_us = pion_prof_now_wall_us();
    g_cpu_start_us = pion_prof_now_cpu_us();
    g_flush_done = 0;
    atomic_store_explicit(&g_flushed, 0, memory_order_release);
    /* A reset after a flush opens a new report: its hooks run again. */
    __atomic_store_n(&pion_prof_active_modes, g_modes, __ATOMIC_RELEASE);
    tls_prof_in_hook = 0;
    pthread_mutex_unlock(&g_ctrl_mu);

    if (!was_paused) {
        pion_prof_resume();
    }
}

static void pion_prof_write_frames(FILE *f, const uintptr_t *frames, uint16_t depth) {
    if (depth == 0) {
        fputs("0x0", f);
        return;
    }
    for (uint16_t i = 0; i < depth; i++) {
        if (i > 0) fputc(',', f);
        fprintf(f, "0x%" PRIxPTR, frames[i]);
    }
}

typedef struct {
    uint16_t tag_id;
    uint32_t stack_id;
    uint64_t count;
    uint64_t bytes;
} PionProfInuseAgg;

typedef struct {
    uint64_t wall_us, cpu_us, hw_inst, hw_cyc;
    int hw_ok;
} PionProfTiming;

/* Read the current window without advancing its baseline or closing
 * hardware counters, even if this particular read fails. */
static PionProfTiming pion_prof_timing_locked(void) {
    PionProfTiming t;
    t.wall_us = g_wall_accum_us;
    t.cpu_us = g_cpu_accum_us;
    t.hw_ok = g_hw_counters_ok;
    t.hw_inst = g_hw_inst_accum;
    t.hw_cyc = g_hw_cyc_accum;
    if (!atomic_load_explicit(&g_paused, memory_order_acquire)) {
        uint64_t nw = pion_prof_now_wall_us();
        uint64_t nc = pion_prof_now_cpu_us();
        if (nw >= g_wall_start_us) t.wall_us += nw - g_wall_start_us;
        if (nc >= g_cpu_start_us) t.cpu_us += nc - g_cpu_start_us;
        if (t.hw_ok) {
            uint64_t inst, cyc;
            t.hw_ok = pion_prof_hw_read(&inst, &cyc);
            if (t.hw_ok) {
                if (inst >= g_hw_inst_start) t.hw_inst += inst - g_hw_inst_start;
                if (cyc >= g_hw_cyc_start) t.hw_cyc += cyc - g_hw_cyc_start;
            }
        }
    }
    if (!t.hw_ok) t.hw_inst = t.hw_cyc = 0;
    return t;
}

/* Caller holds g_retained_mu when enabled, before we take g_stack_mu. */
static int pion_prof_write_report(const char *path, const char *prev, PionProfTiming t) {
    char tmp_path[4160];
    int fd = -1;
    for (unsigned attempt = 0; attempt < 32u; attempt++) {
        int n = snprintf(tmp_path, sizeof(tmp_path), "%s.tmp.%ld.%u",
                         path, (long)getpid(), attempt);
        if (n < 0 || (size_t)n >= sizeof(tmp_path)) return -1;
        int flags = O_WRONLY | O_CREAT | O_EXCL;
#ifdef O_NOFOLLOW
        flags |= O_NOFOLLOW;
#endif
        fd = open(tmp_path, flags, 0600);
        if (fd >= 0) break;
        if (errno != EEXIST) break;
    }
    if (fd < 0) {
        fprintf(stderr, "pion_prof: failed to create temp file for %s: %s\n",
                path, strerror(errno));
        return -1;
    }
    FILE *f = fdopen(fd, "wb");
    if (!f) {
        close(fd);
        (void)unlink(tmp_path);
        fprintf(stderr, "pion_prof: fdopen failed for %s\n", path);
        return -1;
    }

    uint64_t peak_rss_kb = pion_prof_peak_rss_kb();
    uint64_t dropped_cpu = atomic_load_explicit(&g_cpu_dropped, memory_order_relaxed);
    uint64_t dropped_alloc = atomic_load_explicit(&g_dropped_alloc, memory_order_relaxed);
    uint64_t dropped_rc = atomic_load_explicit(&g_dropped_rc, memory_order_relaxed);
    uint64_t dropped_sites = atomic_load_explicit(&g_site_dropped, memory_order_relaxed);
    int ret_trunc = atomic_load_explicit(&g_retained_truncated, memory_order_relaxed);
    uint64_t incomplete_cpu = atomic_load_explicit(&g_cpu_not_whole.incomplete, memory_order_relaxed);
    const char *cpu_stack_mode = "full";
    if (incomplete_cpu != 0) cpu_stack_mode = "partial";
    if ((g_modes & PION_PROF_CPU) == 0 ||
        atomic_load_explicit(&g_cpu_stack_dropped, memory_order_relaxed) != 0) cpu_stack_mode = "pc_only";

    uint64_t res_bytes = atomic_load_explicit(&g_reserved_bytes, memory_order_relaxed);
    uint64_t peak_res_bytes = atomic_load_explicit(&g_peak_reserved_bytes, memory_order_relaxed);
    uint64_t b_alloc_bytes = atomic_load_explicit(&g_backing_alloc_bytes, memory_order_relaxed);
    uint64_t b_alloc_count = atomic_load_explicit(&g_backing_alloc_count, memory_order_relaxed);
    uint64_t b_free_bytes = atomic_load_explicit(&g_backing_free_bytes, memory_order_relaxed);
    uint64_t b_inuse_bytes = (b_alloc_bytes >= b_free_bytes) ? (b_alloc_bytes - b_free_bytes) : 0ULL;

    fprintf(f, "PIONPROF 1\n");
    fprintf(f,
            "META target=%s modes=%" PRIu32 " build_modes=%" PRIu32
            " cpu_stack_mode=%s sample_rate=%" PRIu64 " hz=%" PRIu32
            " retained=%d wall_us=%" PRIu64 " cpu_us=%" PRIu64
            " peak_rss_kb=%" PRIu64 " dropped_cpu=%" PRIu64
            " dropped_alloc=%" PRIu64 " dropped_rc=%" PRIu64
            " dropped_sites=%" PRIu64
            " retained_truncated=%d truncated_cpu=%" PRIu64
            " truncated_alloc=%" PRIu64 " truncated_rc=%" PRIu64
            " incomplete_cpu=%" PRIu64 " incomplete_alloc=%" PRIu64 " incomplete_rc=%" PRIu64 "\n",
            pion_prof_target_name(), g_modes, pion_prof_build_modes, cpu_stack_mode,
            g_sample_rate, g_hz, g_retained_enabled ? 1 : 0,
            t.wall_us, t.cpu_us, peak_rss_kb,
            dropped_cpu, dropped_alloc, dropped_rc, dropped_sites, ret_trunc,
            atomic_load_explicit(&g_cpu_not_whole.truncated, memory_order_relaxed),
            atomic_load_explicit(&g_alloc_not_whole.truncated, memory_order_relaxed),
            atomic_load_explicit(&g_rc_not_whole.truncated, memory_order_relaxed), incomplete_cpu,
            atomic_load_explicit(&g_alloc_not_whole.incomplete, memory_order_relaxed),
            atomic_load_explicit(&g_rc_not_whole.incomplete, memory_order_relaxed));
    fprintf(f,
            "META reserved_bytes=%" PRIu64 " peak_reserved_bytes=%" PRIu64
            " backing_alloc_bytes=%" PRIu64 " backing_alloc_count=%" PRIu64
            " backing_free_bytes=%" PRIu64 " backing_inuse_bytes=%" PRIu64
            " hw_counters_ok=%d hw_instructions=%" PRIu64 " hw_cycles=%" PRIu64 "\n",
            res_bytes, peak_res_bytes,
            b_alloc_bytes, b_alloc_count, b_free_bytes, b_inuse_bytes,
            t.hw_ok, t.hw_inst, t.hw_cyc);
    fprintf(f, "ANCHOR 0x%" PRIxPTR " pion_prof_anchor\n", (uintptr_t)&pion_prof_anchor);

    char exe_path[4096];
    pion_prof_self_exe(exe_path, sizeof(exe_path));
    fprintf(f, "BIN %s\n", exe_path[0] ? exe_path : "<unknown>");

    for (uint32_t i = 0; i < PION_PROF_MAX_TAGS; i++) {
        uint64_t ac = atomic_load_explicit(&g_tags[i].alloc_count, memory_order_relaxed);
        uint64_t ab = atomic_load_explicit(&g_tags[i].alloc_bytes, memory_order_relaxed);
        uint64_t fc = atomic_load_explicit(&g_tags[i].free_count, memory_order_relaxed);
        uint64_t fb = atomic_load_explicit(&g_tags[i].free_bytes, memory_order_relaxed);
        uint64_t ri = atomic_load_explicit(&g_tags[i].rc_inc, memory_order_relaxed);
        uint64_t rd = atomic_load_explicit(&g_tags[i].rc_dec, memory_order_relaxed);
        uint64_t rai = atomic_load_explicit(&g_tags[i].rc_atomic_inc, memory_order_relaxed);
        uint64_t rad = atomic_load_explicit(&g_tags[i].rc_atomic_dec, memory_order_relaxed);
        uint64_t rdes = atomic_load_explicit(&g_tags[i].rc_destroy, memory_order_relaxed);
        uint64_t rimm = atomic_load_explicit(&g_tags[i].rc_immortal, memory_order_relaxed);
        if (ac || ab || fc || fb || ri || rd || rai || rad || rdes || rimm) {
            uint64_t ic = (ac >= fc) ? (ac - fc) : 0ULL;
            uint64_t ib = (ab >= fb) ? (ab - fb) : 0ULL;
            fprintf(f,
                    "TAG %" PRIu32 " %" PRIu64 " %" PRIu64 " %" PRIu64 " %" PRIu64
                    " %" PRIu64 " %" PRIu64 " %" PRIu64 " %" PRIu64 " %" PRIu64
                    " %" PRIu64 " %" PRIu64 " %" PRIu64 "\n",
                    i, ac, ab, fc, fb, ic, ib, ri, rd, rai, rad, rdes, rimm);
        }
    }

    for (uint32_t i = 0; i < PION_PROF_TYPE_SLOTS; i++) {
        if (atomic_load_explicit(&g_types[i].state, memory_order_acquire) != 2u) continue;
        uint64_t ac = atomic_load_explicit(&g_types[i].alloc_count, memory_order_relaxed);
        uint64_t ab = atomic_load_explicit(&g_types[i].alloc_bytes, memory_order_relaxed);
        uint64_t fc = atomic_load_explicit(&g_types[i].free_count, memory_order_relaxed);
        uint64_t fb = atomic_load_explicit(&g_types[i].free_bytes, memory_order_relaxed);
        if (ac || ab || fc || fb) {
            uint64_t ic = (ac >= fc) ? (ac - fc) : 0ULL;
            uint64_t ib = (ab >= fb) ? (ab - fb) : 0ULL;
#if UINTPTR_MAX > 0xffffffffu
            if ((g_types[i].drop_fn & ((uintptr_t)1u << 63)) != 0u) {
                uint64_t mask = (uint64_t)(g_types[i].drop_fn & ~((uintptr_t)1u << 63));
                fprintf(f,
                        "TYPE %" PRIu16 " sym:pion_drop_mask_0x%" PRIx64 " %" PRIu64 " %" PRIu64
                        " %" PRIu64 " %" PRIu64 " %" PRIu64 " %" PRIu64 "\n",
                        g_types[i].type_tag, mask, ac, ab, fc, fb, ic, ib);
            } else
#endif
            {
                fprintf(f,
                        "TYPE %" PRIu16 " 0x%" PRIxPTR " %" PRIu64 " %" PRIu64
                        " %" PRIu64 " %" PRIu64 " %" PRIu64 " %" PRIu64 "\n",
                        g_types[i].type_tag, g_types[i].drop_fn, ac, ab, fc, fb, ic, ib);
            }
        }
    }

    for (uint32_t i = 0; i < PION_PROF_CPU_SLOTS; i++) {
        uintptr_t pc = atomic_load_explicit(&g_cpu_table[i].pc, memory_order_relaxed);
        uint64_t cnt = atomic_load_explicit(&g_cpu_table[i].count, memory_order_relaxed);
        if (pc != 0 && cnt > 0) {
            fprintf(f, "CPU_PC 0x%" PRIxPTR " %" PRIu64 "\n", pc, cnt);
        }
    }
    for (uint32_t i = 0; i < PION_PROF_SITE_SLOTS; i++) {
        if (atomic_load_explicit(&g_sites[i].state, memory_order_acquire) != 2u) continue;
        uint64_t sc = atomic_load_explicit(&g_sites[i].count, memory_order_relaxed);
        if (sc == 0) continue;
        uint64_t sb = atomic_load_explicit(&g_sites[i].bytes, memory_order_relaxed);
        const char *op = (g_sites[i].op_kind == PION_PROF_SITE_ALLOC) ? "alloc"
                       : (g_sites[i].op_kind == PION_PROF_SITE_RC_INC) ? "rc_inc"
                       : "rc_dec";
        fprintf(f, "SITE %" PRIu64 " %s %" PRIu64 " %" PRIu64 "\n",
                g_sites[i].site_id, op, sc, sb);
    }
    for (uint32_t i = 0; i < PION_PROF_CPU_STACKS; i++) {
        const PionProfCpuStack *e = &g_cpu_stacks[i];
        if (atomic_load_explicit(&e->state, memory_order_acquire) != 2) continue;
        uint64_t cnt = atomic_load_explicit(&e->count, memory_order_relaxed);
        if (cnt == 0) continue;
        fprintf(f, "STACK cpu 0 %" PRIu64 " 0 ", cnt);
        pion_prof_write_frames(f, &g_cpu_frames[e->frame_off], (uint16_t)e->depth);
        fputc('\n', f);
    }

    pthread_mutex_lock(&g_stack_mu);
    for (uint32_t i = 0; i < g_stacks_len; i++) {
        const PionProfStackEntry *e = &g_stacks[i];
        const char *kname = (e->kind == PION_STACK_ALLOC) ? "alloc"
                          : (e->kind == PION_STACK_RC) ? "rc"
                          : (e->kind == PION_STACK_ALLOC_RT) ? "alloc_rt"
                          : (e->kind == PION_STACK_RC_RT) ? "rc_rt"
                          : "backing";
        fprintf(f, "STACK %s %" PRIu16 " %" PRIu64 " %" PRIu64 " ",
                kname, e->tag_id, e->count, e->bytes);
        pion_prof_write_frames(f, e->depth ? &g_stack_frames[e->frame_off] : NULL, e->depth);
        fputc('\n', f);
    }

    if (g_retained_enabled) {
        if (g_retained_len > 0 && g_retained_cap > 0) {
            /* Aggregate retained live objects by (tag_id, stack_id) */
            size_t agg_cap = 256u;
            while (agg_cap < g_retained_len * 2u && agg_cap < 524288u) agg_cap *= 2u;
            PionProfInuseAgg *agg = (PionProfInuseAgg *)calloc(agg_cap, sizeof(PionProfInuseAgg));
            if (agg) {
                size_t amask = agg_cap - 1u;
                for (size_t i = 0; i < g_retained_cap; i++) {
                    if (g_retained_tab[i].state != 1u) continue;
                    uint16_t tid = g_retained_tab[i].tag_id;
                    uint32_t sid = g_retained_tab[i].stack_id;
                    uint64_t h = pion_prof_mix64(((uint64_t)tid << 32) | (uint64_t)sid);
                    size_t idx = (size_t)h & amask;
                    for (size_t probe = 0; probe < agg_cap; probe++) {
                        size_t s = (idx + probe) & amask;
                        if (agg[s].count == 0) {
                            agg[s].tag_id = tid;
                            agg[s].stack_id = sid;
                            agg[s].count = 1;
                            agg[s].bytes = (uint64_t)g_retained_tab[i].size;
                            break;
                        }
                        if (agg[s].tag_id == tid && agg[s].stack_id == sid) {
                            agg[s].count += 1;
                            agg[s].bytes += (uint64_t)g_retained_tab[i].size;
                            break;
                        }
                    }
                }
                for (size_t i = 0; i < agg_cap; i++) {
                    if (agg[i].count == 0) continue;
                    fprintf(f, "STACK inuse %" PRIu16 " %" PRIu64 " %" PRIu64 " ",
                            agg[i].tag_id, agg[i].count, agg[i].bytes);
                    if (agg[i].stack_id > 0 && agg[i].stack_id <= g_stacks_len) {
                        const PionProfStackEntry *se = &g_stacks[agg[i].stack_id - 1u];
                        pion_prof_write_frames(f, se->depth ? &g_stack_frames[se->frame_off] : NULL, se->depth);
                    } else {
                        fputs("0x0", f);
                    }
                    fputc('\n', f);
                }
                free(agg);
            }
        }
    }
    pthread_mutex_unlock(&g_stack_mu);
    int write_err = ferror(f) != 0;
    if (fflush(f) != 0) write_err = 1;
    if (fclose(f) != 0) write_err = 1;
    if (write_err) {
        (void)unlink(tmp_path);
        fprintf(stderr, "pion_prof: failed to write %s\n", path);
        return -1;
    }
    if (prev) (void)rename(path, prev);
    if (rename(tmp_path, path) != 0) {
        int saved_e = errno;
        (void)unlink(tmp_path);
        fprintf(stderr, "pion_prof: failed to rename temp file to %s: %s\n",
                path, strerror(saved_e));
        return -1;
    }
    return 0;
}

int pion_prof_snapshot(const char *path) {
    if (tls_prof_in_hook || !atomic_load_explicit(&g_enabled, memory_order_acquire)) return -1;
    char snap[PION_PROF_PATH_CAP + 5], prev[sizeof(snap) + 5];
    int rotate = !path || !path[0];
    if (rotate) {
        if (!pion_prof_expand_out_path(g_out_template, snap, PION_PROF_PATH_CAP,
                                       (unsigned long)getpid())) return -1;
        memcpy(snap + strlen(snap), ".snap", sizeof(".snap"));
        int n = snprintf(prev, sizeof(prev), "%s.prev", snap);
        if (n < 0 || (size_t)n >= sizeof(prev)) return -1;
        path = snap;
    }

    int rc = -1;
    tls_prof_in_hook = 1;
    /* Serialize rotation and exclude reset throughout the live table scan. */
    pthread_mutex_lock(&g_ctrl_mu);
    if (!g_flush_done) {
        PionProfTiming t = pion_prof_timing_locked();
        if (g_retained_enabled) pthread_mutex_lock(&g_retained_mu);
        rc = pion_prof_write_report(path, rotate ? prev : NULL, t);
        if (g_retained_enabled) pthread_mutex_unlock(&g_retained_mu);
    }
    pthread_mutex_unlock(&g_ctrl_mu);
    tls_prof_in_hook = 0;
    return rc;
}

static void pion_prof_flush_impl(void (*after_ctrl_unlock)(void)) {
    if (tls_prof_in_hook) return;
    if (!atomic_load_explicit(&g_enabled, memory_order_acquire)) return;
    int expected = 0;
    if (!atomic_compare_exchange_strong_explicit(&g_flushed, &expected, 1,
                                                 memory_order_acq_rel, memory_order_acquire)) {
        return;
    }

    tls_prof_in_hook = 1;

    pion_prof_snap_shutdown();
    pthread_mutex_lock(&g_ctrl_mu);
    g_flush_done = 1;
    pion_prof_cpu_stop_locked();
    PionProfTiming t = pion_prof_timing_locked();
    /* The counters end with the report (a later reset reports them as unavailable). */
    pion_prof_hw_close();
    g_hw_counters_ok = 0;
    atomic_store_explicit(&g_paused, 1, memory_order_release);
    /* Take matching snapshots of managed counters and retained sites even
     * if other threads retire live objects while the report is written.
     * The hooks stop here, once, under g_ctrl_mu (a later reset restores
     * them) and with the retained table locked (g_ctrl_mu -> g_retained_mu,
     * as in reset): counted events stop at the pause, and slab and large
     * retirements share the snapshot's boundary. */
    if (g_retained_enabled) pthread_mutex_lock(&g_retained_mu);
    __atomic_store_n(&pion_prof_active_modes, 0u, __ATOMIC_RELEASE);
    pthread_mutex_unlock(&g_ctrl_mu);
    if (after_ctrl_unlock) after_ctrl_unlock();

    char path[PION_PROF_PATH_CAP];
    if (pion_prof_expand_out_path(g_out_template, path, sizeof(path), (unsigned long)getpid()))
        (void)pion_prof_write_report(path, NULL, t);
    if (g_retained_enabled) pthread_mutex_unlock(&g_retained_mu);
    tls_prof_in_hook = 0;
}

void pion_prof_flush(void) {
    pion_prof_flush_impl(NULL);
}

void pion_prof_flush_for_test(void (*after_ctrl_unlock)(void)) {
    pion_prof_flush_impl(after_ctrl_unlock);
}

int32_t pion_rt_budget_counters(int64_t *out, int32_t count) {
    if (out && count > 0) {
        memset(out, 0, (size_t)count * sizeof(int64_t));
    }
    uint32_t active = __atomic_load_n(&pion_prof_active_modes, __ATOMIC_RELAXED);
    if (!atomic_load_explicit(&g_enabled, memory_order_acquire) ||
        (active & (PION_PROF_ALLOC | PION_PROF_RC)) == 0u) {
        return 0;
    }
    uint64_t heap_allocs = 0u;
    uint64_t heap_alloc_bytes = 0u;
    uint64_t rc_inc = 0u;
    uint64_t rc_dec = 0u;
    uint64_t rc_destroy = 0u;
    for (uint32_t i = 0; i < PION_PROF_MAX_TAGS; i++) {
        heap_allocs += atomic_load_explicit(&g_tags[i].alloc_count, memory_order_relaxed);
        heap_alloc_bytes += atomic_load_explicit(&g_tags[i].alloc_bytes, memory_order_relaxed);
        rc_inc += atomic_load_explicit(&g_tags[i].rc_inc, memory_order_relaxed);
        rc_inc += atomic_load_explicit(&g_tags[i].rc_atomic_inc, memory_order_relaxed);
        rc_dec += atomic_load_explicit(&g_tags[i].rc_dec, memory_order_relaxed);
        rc_dec += atomic_load_explicit(&g_tags[i].rc_atomic_dec, memory_order_relaxed);
        rc_destroy += atomic_load_explicit(&g_tags[i].rc_destroy, memory_order_relaxed);
    }
    uint64_t backing_allocs = atomic_load_explicit(&g_backing_alloc_count, memory_order_relaxed);
    uint64_t backing_alloc_bytes = atomic_load_explicit(&g_backing_alloc_bytes, memory_order_relaxed);
    if (out && count > 0) {
        const uint64_t vals[8] = {
            heap_allocs,
            heap_alloc_bytes,
            backing_allocs,
            backing_alloc_bytes,
            rc_inc,
            rc_dec,
            rc_destroy,
            (uint64_t)active,
        };
        int32_t n = count < 8 ? count : 8;
        for (int32_t k = 0; k < n; k++) {
            out[k] = vals[k] > (uint64_t)INT64_MAX ? INT64_MAX : (int64_t)vals[k];
        }
    }
    return 1;
}

#endif /* _WIN32 */
