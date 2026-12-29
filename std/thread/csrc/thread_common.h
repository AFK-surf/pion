#ifndef PION_THREAD_COMMON_H
#define PION_THREAD_COMMON_H

#include <errno.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "pion_ioerr.h"

/* Runtime entries, declared here because Pion code cannot bind them
 * (E_RESERVED_RUNTIME_SYM). This glue ships with the runtime it links. */
extern void pion_enter_mt(void);
extern uint64_t pion_cur_tid(void);
extern void pion_rc_freeze(void *obj);
extern void pion_rc_inc(void *obj);
extern void pion_rc_dec(void *obj);

#define PION_THREAD_STACK (8u * 1024u * 1024u) /* the size `spawn` uses */

/* Platform lock/condvar hooks implemented by thread_posix.c / thread_win.c. */
static void tp_qmu_init(tp_qmu_t *m);
static void tp_qmu_destroy(tp_qmu_t *m);
static void tp_qmu_lock(tp_qmu_t *m);
static void tp_qmu_unlock(tp_qmu_t *m);
static void tp_mu_init(tp_mu_t *m);
static void tp_mu_lock(tp_mu_t *m);
static void tp_mu_unlock(tp_mu_t *m);
static void tp_cv_init(tp_cv_t *c);
static void tp_cv_wait(tp_cv_t *c, tp_mu_t *m);
static void tp_cv_signal(tp_cv_t *c);
static void tp_cv_broadcast(tp_cv_t *c);
static void tp_yield(void);

/* `slot` is the storage of a one-element Array holding a `() -> Unit`
 * closure. Returns the closure, frozen and with a reference for the new
 * thread.
 *
 * The switch to multi-threaded mode is made here, on the starting thread and
 * before the new one exists: until it is made, RC, the allocator and Mutex
 * take their single-threaded paths, so if the new thread made it, the two
 * would race until then. */
static _Thread_local int t_thread_mt_ready = 0;

static void *thread_claim(void *slot) {
    void *clo = *(void **)slot;
    if (!t_thread_mt_ready) {
        pion_enter_mt();
        t_thread_mt_ready = 1;
    }
    pion_rc_freeze(clo);
    pion_rc_inc(clo);
    return clo;
}

/* The new thread's whole run: a closure's first word is its code, which takes
 * the closure. Drops the thread's reference (and with the last one the
 * captured values) before the thread counts as ended. */
static void thread_run(void *clo) {
    /* Sets the thread up at once, as `spawn` does, not at its first shared
     * object: until then a CPU profile sees its samples without their callers. */
    (void)pion_cur_tid();
    (*(void (**)(void *))clo)(clo);
    pion_rc_dec(clo);
}

static void thread_fail(int e, char *err) {
    char msg[PION_IOERR_MSG_CAP];
    snprintf(msg, sizeof(msg), "start thread: %s", strerror(e));
    pion_ioerr_set(err, PION_IOERR_RECORD_CAP, pion_ioerr_kind_from_errno(e), e, msg);
}

/* Freezes a `() -> Unit` closure from a one-element Array slot, retains one
 * owning reference, and switches to multi-threaded mode so the closure token
 * can cross a queue inside `Pool`. The caller must hand every packed token to
 * either `pion_thread_run_task` or `pion_thread_drop_task` exactly once. */
int64_t pion_thread_pack_task(void *slot) {
    return (int64_t)(intptr_t)thread_claim(slot);
}

/* Executes a packed closure token and drops its owning reference. */
void pion_thread_run_task(int64_t task) {
    if (task != 0) {
        void *clo = (void *)(intptr_t)task;
        (*(void (**)(void *))clo)(clo);
        pion_rc_dec(clo);
    }
}

/* Drops a packed closure token without executing it. */
void pion_thread_drop_task(int64_t task) {
    if (task != 0) {
        pion_rc_dec((void *)(intptr_t)task);
    }
}

/* --- Per-worker work-stealing queues for Pool CPU workers ---
 *
 * Slots live in append-only chunks (never relocated) and carry a packed
 * `(gen << 24) | (open << 23) | active` tag so concurrent `submit`/`close`
 * racing with `join` can never use-after-free, while queue buffers are freed
 * immediately on `join`. */
#define TP_CHUNK_SHIFT 6u
#define TP_CHUNK_SIZE  (1u << TP_CHUNK_SHIFT)
#define TP_MAX_CHUNKS  1024u
#define TP_IDX_MASK    0xffffffULL
#define TP_OPEN_BIT    (1ULL << 23)
#define TP_ACTIVE_MASK 0x7fffffULL
#define TP_GEN_SHIFT   24u
#define TP_GEN_MASK    0x7fffffffffULL /* keep handles positive in int64_t */

typedef struct {
    tp_qmu_t mu;
    uint32_t head;
    uint32_t tail;
    uint32_t cap;
    uint8_t closed;
    _Atomic uint32_t count;
    int64_t *buf;
    char pad[64];
} PionWorkQ;

typedef struct PionPoolSlot {
    _Atomic uint64_t tag;
    uint32_t next_free;
    int32_t n_cpu;
    _Atomic uint32_t next_q;
    _Atomic int32_t sleepers;
    uint8_t wake_closed;
    uint64_t wake_seq;
    tp_mu_t wake_mu;
    tp_cv_t wake_cv;
    PionWorkQ *qs;
} PionPoolSlot;

static tp_mu_t g_pool_mu = TP_MU_INIT;
static _Atomic(PionPoolSlot *) g_pool_chunks[TP_MAX_CHUNKS];
static uint32_t g_pool_alloc_n = 0;
static uint32_t g_pool_free_head = UINT32_MAX;

static PionPoolSlot *pool_lookup(int64_t handle, uint64_t *out_gen) {
    if (handle <= 0) return NULL;
    uint32_t idx = (uint32_t)((uint64_t)handle & TP_IDX_MASK);
    uint32_t chunk_i = idx >> TP_CHUNK_SHIFT;
    if (chunk_i >= TP_MAX_CHUNKS) return NULL;
    PionPoolSlot *chunk = atomic_load_explicit(&g_pool_chunks[chunk_i], memory_order_acquire);
    if (!chunk) return NULL;
    *out_gen = (uint64_t)handle >> TP_GEN_SHIFT;
    return &chunk[idx & (TP_CHUNK_SIZE - 1u)];
}

static PionPoolSlot *pool_acquire(int64_t handle, int require_open) {
    uint64_t gen = 0;
    PionPoolSlot *s = pool_lookup(handle, &gen);
    if (!s) return NULL;
    uint64_t t = atomic_load_explicit(&s->tag, memory_order_acquire);
    for (;;) {
        if (((t >> TP_GEN_SHIFT) & TP_GEN_MASK) != gen) return NULL;
        if (require_open && (t & TP_OPEN_BIT) == 0) return NULL;
        if ((t & TP_ACTIVE_MASK) == TP_ACTIVE_MASK) {
            tp_yield();
            t = atomic_load_explicit(&s->tag, memory_order_acquire);
            continue;
        }
        uint64_t next = require_open ? (t + 1u) : ((t & ~TP_OPEN_BIT) + 1u);
        if (atomic_compare_exchange_weak_explicit(
                &s->tag, &t, next, memory_order_acquire, memory_order_relaxed)) {
            return s;
        }
    }
}

static void pool_release(PionPoolSlot *s) {
    atomic_fetch_sub_explicit(&s->tag, 1u, memory_order_release);
}

static int64_t wq_pop_locked(PionWorkQ *q) {
    uint32_t n = atomic_load_explicit(&q->count, memory_order_relaxed);
    if (n == 0) return 0;
    uint32_t mask = q->cap - 1u;
    int64_t task = q->buf[q->head & mask];
    q->head++;
    atomic_store_explicit(&q->count, n - 1u, memory_order_relaxed);
    return task;
}

static int64_t wq_try_pop(PionWorkQ *q, int force_lock) {
    if (!force_lock && atomic_load_explicit(&q->count, memory_order_relaxed) == 0) {
        return 0;
    }
    tp_qmu_lock(&q->mu);
    int64_t task = wq_pop_locked(q);
    tp_qmu_unlock(&q->mu);
    return task;
}

static int64_t wq_scan(PionPoolSlot *s, int32_t id, int force_lock) {
    int32_t n = s->n_cpu;
    int64_t t = wq_try_pop(&s->qs[id], force_lock);
    if (t != 0) return t;
    for (int32_t off = 1; off < n; off++) {
        int32_t victim = id + off;
        if (victim >= n) victim -= n;
        t = wq_try_pop(&s->qs[victim], force_lock);
        if (t != 0) return t;
    }
    return 0;
}

/* Allocates and initializes a per-worker CPU queue pool for `n_cpu` workers.
 * Returns a positive opaque handle, or 0 on allocation failure. */
int64_t pion_pool_new(int32_t n_cpu) {
    if (n_cpu < 1) n_cpu = 1;
    PionWorkQ *qs = (PionWorkQ *)calloc((size_t)n_cpu, sizeof(PionWorkQ));
    if (!qs) return 0;
    for (int32_t i = 0; i < n_cpu; i++) {
        tp_qmu_init(&qs[i].mu);
        atomic_init(&qs[i].count, 0u);
    }
    tp_mu_lock(&g_pool_mu);
    uint32_t idx;
    PionPoolSlot *s;
    if (g_pool_free_head != UINT32_MAX) {
        idx = g_pool_free_head;
        PionPoolSlot *chunk = atomic_load_explicit(&g_pool_chunks[idx >> TP_CHUNK_SHIFT], memory_order_relaxed);
        s = &chunk[idx & (TP_CHUNK_SIZE - 1u)];
        g_pool_free_head = s->next_free;
    } else {
        idx = g_pool_alloc_n;
        uint32_t chunk_i = idx >> TP_CHUNK_SHIFT;
        if (chunk_i >= TP_MAX_CHUNKS || idx > TP_IDX_MASK) {
            tp_mu_unlock(&g_pool_mu);
            for (int32_t i = 0; i < n_cpu; i++) tp_qmu_destroy(&qs[i].mu);
            free(qs);
            return 0;
        }
        PionPoolSlot *chunk = atomic_load_explicit(&g_pool_chunks[chunk_i], memory_order_relaxed);
        if (!chunk) {
            chunk = (PionPoolSlot *)calloc(TP_CHUNK_SIZE, sizeof(PionPoolSlot));
            if (!chunk) {
                tp_mu_unlock(&g_pool_mu);
                for (int32_t i = 0; i < n_cpu; i++) tp_qmu_destroy(&qs[i].mu);
                free(qs);
                return 0;
            }
            for (uint32_t k = 0; k < TP_CHUNK_SIZE; k++) {
                atomic_init(&chunk[k].tag, 0ULL);
                tp_mu_init(&chunk[k].wake_mu);
                tp_cv_init(&chunk[k].wake_cv);
            }
            atomic_store_explicit(&g_pool_chunks[chunk_i], chunk, memory_order_release);
        }
        g_pool_alloc_n = idx + 1u;
        s = &chunk[idx & (TP_CHUNK_SIZE - 1u)];
    }
    uint64_t gen = ((atomic_load_explicit(&s->tag, memory_order_relaxed) >> TP_GEN_SHIFT) + 1u) & TP_GEN_MASK;
    if (gen == 0) gen = 1u;
    s->n_cpu = n_cpu;
    atomic_init(&s->next_q, 0u);
    atomic_init(&s->sleepers, 0);
    s->wake_closed = 0;
    s->wake_seq = 0;
    s->qs = qs;
    atomic_store_explicit(&s->tag, (gen << TP_GEN_SHIFT) | TP_OPEN_BIT, memory_order_release);
    tp_mu_unlock(&g_pool_mu);
    return (int64_t)((gen << TP_GEN_SHIFT) | (uint64_t)idx);
}

/* Submits a packed closure token to one of the pool's per-worker queues.
 * Returns 1 if accepted (worker will run it), 0 if closed or out of memory. */
int32_t pion_pool_submit(int64_t handle, int64_t task) {
    PionPoolSlot *s = pool_acquire(handle, 1);
    if (!s) return 0;
    int32_t n = s->n_cpu;
    uint32_t qidx = atomic_fetch_add_explicit(&s->next_q, 1u, memory_order_relaxed) % (uint32_t)n;
    PionWorkQ *q = &s->qs[qidx];
    int accepted = 0;
    int need_wake = 0;
    tp_qmu_lock(&q->mu);
    if (!q->closed) {
        uint32_t count = atomic_load_explicit(&q->count, memory_order_relaxed);
#if SIZE_MAX / 8u < UINT32_MAX
        const uint32_t max_half_cap = (uint32_t)((SIZE_MAX / sizeof(int64_t)) >> 1);
#else
        const uint32_t max_half_cap = UINT32_MAX >> 1;
#endif
        if (count == q->cap && q->cap <= max_half_cap) {
            uint32_t ncap = q->cap < 64u ? 64u : q->cap * 2u;
            int64_t *nbuf = (int64_t *)malloc((size_t)ncap * sizeof(int64_t));
            if (nbuf) {
                uint32_t old_cap = q->cap;
                if (old_cap > 0) {
                    uint32_t mask = old_cap - 1u;
                    uint32_t start = q->head & mask;
                    uint32_t first = old_cap - start;
                    if (first > count) first = count;
                    memcpy(nbuf, q->buf + start, (size_t)first * sizeof(int64_t));
                    if (count > first) {
                        memcpy(nbuf + first, q->buf, (size_t)(count - first) * sizeof(int64_t));
                    }
                    free(q->buf);
                }
                q->buf = nbuf;
                q->cap = ncap;
                q->head = 0;
                q->tail = count;
            }
        }
        if (count < q->cap) {
            q->buf[q->tail & (q->cap - 1u)] = task;
            q->tail++;
            atomic_store_explicit(&q->count, count + 1u, memory_order_release);
            accepted = 1;
            /* Reading sleepers while holding q->mu pairs with the worker's
             * seq_cst sleepers++ followed by locking every q->mu. */
            need_wake = atomic_load_explicit(&s->sleepers, memory_order_relaxed) > 0;
        }
    }
    tp_qmu_unlock(&q->mu);
    if (need_wake) {
        tp_mu_lock(&s->wake_mu);
        s->wake_seq++;
        tp_cv_signal(&s->wake_cv);
        tp_mu_unlock(&s->wake_mu);
    }
    pool_release(s);
    return accepted;
}

/* Pops the next task for worker `id`, stealing from peer queues when local is
 * empty. Returns 0 only after `pion_pool_close` and every queue is drained. */
int64_t pion_pool_pop(int64_t handle, int32_t id) {
    uint64_t gen = 0;
    PionPoolSlot *s = pool_lookup(handle, &gen);
    if (!s) return 0;
    for (;;) {
        int64_t task = wq_scan(s, id, 0);
        if (task != 0) return task;
        tp_mu_lock(&s->wake_mu);
        uint64_t seen = s->wake_seq;
        int closed_now = s->wake_closed;
        if (!closed_now) {
            atomic_fetch_add_explicit(&s->sleepers, 1, memory_order_seq_cst);
        }
        tp_mu_unlock(&s->wake_mu);
        if (closed_now) {
            return wq_scan(s, id, 1);
        }
        task = wq_scan(s, id, 1);
        if (task != 0) {
            atomic_fetch_sub_explicit(&s->sleepers, 1, memory_order_release);
            return task;
        }
        tp_mu_lock(&s->wake_mu);
        while (!s->wake_closed && s->wake_seq == seen) {
            tp_cv_wait(&s->wake_cv, &s->wake_mu);
        }
        int closed_after = s->wake_closed;
        atomic_fetch_sub_explicit(&s->sleepers, 1, memory_order_release);
        tp_mu_unlock(&s->wake_mu);
        if (closed_after) {
            return wq_scan(s, id, 1);
        }
    }
}

/* Marks all queues closed and wakes every sleeping CPU worker. */
void pion_pool_close(int64_t handle) {
    PionPoolSlot *s = pool_acquire(handle, 0);
    if (!s) return;
    int32_t n = s->n_cpu;
    for (int32_t i = 0; i < n; i++) {
        tp_qmu_lock(&s->qs[i].mu);
        s->qs[i].closed = 1;
        tp_qmu_unlock(&s->qs[i].mu);
    }
    tp_mu_lock(&s->wake_mu);
    s->wake_closed = 1;
    s->wake_seq++;
    tp_cv_broadcast(&s->wake_cv);
    tp_mu_unlock(&s->wake_mu);
    pool_release(s);
}

/* Retires a pool slot after `pion_pool_close` and after every CPU worker has
 * been joined. Waits for any in-flight `submit`/`close` lease to drain. */
void pion_pool_free(int64_t handle) {
    uint64_t gen = 0;
    PionPoolSlot *s = pool_lookup(handle, &gen);
    if (!s) return;
    uint64_t next_gen = (gen + 1u) & TP_GEN_MASK;
    if (next_gen == 0) next_gen = 1u;
    uint64_t t = atomic_load_explicit(&s->tag, memory_order_acquire);
    for (;;) {
        if (((t >> TP_GEN_SHIFT) & TP_GEN_MASK) != gen) return;
        if ((t & TP_OPEN_BIT) != 0) {
            (void)atomic_compare_exchange_weak_explicit(
                &s->tag, &t, t & ~TP_OPEN_BIT, memory_order_acq_rel, memory_order_acquire);
            continue;
        }
        if ((t & TP_ACTIVE_MASK) != 0) {
            tp_yield();
            t = atomic_load_explicit(&s->tag, memory_order_acquire);
            continue;
        }
        if (atomic_compare_exchange_weak_explicit(
                &s->tag, &t, next_gen << TP_GEN_SHIFT, memory_order_acq_rel, memory_order_acquire)) {
            break;
        }
    }
    PionWorkQ *qs = s->qs;
    int32_t n = s->n_cpu;
    /* Establish explicit mutex happens-before edges before destroying queue
     * mutexes or freeing buffers so TSan sees synchronization even when
     * thread_posix.c is compiled without -fsanitize=thread. */
    tp_mu_lock(&s->wake_mu);
    tp_mu_unlock(&s->wake_mu);
    s->qs = NULL;
    if (qs) {
        for (int32_t i = 0; i < n; i++) {
            tp_qmu_lock(&qs[i].mu);
            tp_qmu_unlock(&qs[i].mu);
            tp_qmu_destroy(&qs[i].mu);
            free(qs[i].buf);
        }
        free(qs);
    }
    tp_mu_lock(&g_pool_mu);
    s->next_free = g_pool_free_head;
    g_pool_free_head = (uint32_t)((uint64_t)handle & TP_IDX_MASK);
    tp_mu_unlock(&g_pool_mu);
}

#endif
