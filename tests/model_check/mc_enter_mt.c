#include "mc_common.h"

static PionArray *root;
static void *child;
static _Atomic uint32_t guard, tl_id;
static unsigned initialized;
static int st_handoff;

static uint64_t init_tls(void) { return 42; }

static void init_once(void) {
    assert(initialized == 0);
    pion_once_call((uint32_t *)&guard, init_once);
    initialized = 42;
}

static void *enter_mt(void *arg) {
    mc_worker((uintptr_t)arg);
    pion_enter_mt();
    assert(atomic_load_explicit(&g_pion_mt, memory_order_acquire) == 2);
    assert(PION_HDR_IMMORTAL(pion_hdr(root)));
    assert(pion_hdr(root)->owner_tid == 0);
    assert(pion_hdr(child)->owner_tid == 0);
    assert(PION_HDR_FLAGS(pion_hdr(child)) & PION_FLAG_FROZEN);
    if (st_handoff) {
        assert(tls_state.tid == 0);
        assert(pion_cur_tid() >= 2);
    }
    pion_once_call((uint32_t *)&guard, init_once);
    assert(initialized == 42);
    assert(pion_tls_raw() == &tls_state);
    assert(pion_cur_tid() == tls_state.tid);
    mc_thread_cleanup();
    return NULL;
}

#if PION_TP_CACHE && !defined(MC_ST_HANDOFF)
static _Atomic int first_attached;

static void *cache_cycle(void *arg) {
    mc_worker((uintptr_t)arg);
    uint64_t tid = pion_cur_tid();
    assert(tid >= 2 && pion_tls_raw() == &tls_state && tls_state.tid == tid);
    if ((uintptr_t)arg == 1)
        atomic_store_explicit(&first_attached, 1, memory_order_release);
    mc_thread_cleanup();
    return NULL;
}
#endif

int main(void) {
    mc_setup();
#if PION_TP_CACHE && !defined(MC_ST_HANDOFF)
    pion_enter_mt();
    pthread_t a = mc_start(cache_cycle, 1);
    while (!atomic_load_explicit(&first_attached, memory_order_acquire)) PION_MC_JITTER();
    pthread_t b = mc_start(cache_cycle, 2);
#ifndef __GENMC__
    /* One live collider is enough to cover reuse of the retired slot in
     * RC11. The stress run also keeps a second collider in flight. */
    pthread_t c = mc_start(cache_cycle, 3);
#endif
    mc_join(a);
    /* Reuse the exited thread's TP while the colliding workers may still
     * be attaching to or draining the same bucket. */
    pthread_t d = mc_start(cache_cycle, 1);
    mc_join(b);
#ifndef __GENMC__
    mc_join(c);
#endif
    mc_join(d);
    size_t bucket = ((64u >> 12) ^ (64u >> 6)) & PION_TP_MASK;
    for (size_t i = bucket; i < bucket + 4; ++i)
        assert(atomic_load_explicit(&g_tp_cache[i].tp, memory_order_acquire) == 0);
#else
#ifdef MC_ST_HANDOFF
    st_handoff = 1;
    assert(pion_tl_get((uint32_t *)&tl_id, init_tls, 0) == 42);
    assert(tls_state.tid == 1 && atomic_load(&g_tl.st_bound) == 1);
#endif
    root = pion_arr_new(1, 1);
    child = pion_alloc(8, PION_TAG_STRUCT, NULL);
    pion_arr_push_owned(root, (int64_t)(intptr_t)child);
    pion_rc_immortalize(root);
#ifdef MC_ST_HANDOFF
    mc_phase_threads(1);
    mc_join(mc_start(enter_mt, 1));
    assert(tls_state.tid == 1 && pion_cur_tid() == 1 && pion_tls_raw() == &tls_state);
#else
    mc_phase_threads(3);
    pthread_t a = mc_start(enter_mt, 1);
    pthread_t b = mc_start(enter_mt, 2);
    pthread_t c = mc_start(enter_mt, 3);
    mc_join(a);
    mc_join(b);
    mc_join(c);
#endif
    assert(g_imm_roots.len == 0);
#endif
    mc_thread_cleanup();
    return 0;
}
