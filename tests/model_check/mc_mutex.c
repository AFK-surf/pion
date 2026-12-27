#include "mc_common.h"

static void *mutex;
static _Atomic unsigned drops;
static _Atomic int value_ready[4];
static int reentry_seen;
static uint64_t *values[4];

static void drop_value(void *value) {
    (void)value;
    atomic_fetch_add_explicit(&drops, 1, memory_order_relaxed);
}

static uint64_t *new_value(void) {
    return pion_alloc(sizeof(uint64_t), PION_TAG_STRUCT, drop_value);
}

static void *replace(void *arg) {
    uintptr_t id = (uintptr_t)arg;
    mc_worker(id);
    uint64_t *next = values[id];
#ifdef MC_TRY_LOCK
    /* Try once, then let the blocking lock guarantee progress on contention. */
    int64_t value = -1;
    int32_t result = pion_mutex_try_lock(mutex, &value);
    assert(result == 0 || result == 1);
    if (!result) {
        assert(value == -1);
        value = pion_mutex_lock(mutex);
    }
    uint64_t *old = (void *)(intptr_t)value;
#else
    uint64_t *old = (void *)(intptr_t)pion_mutex_lock(mutex);
#endif
    uintptr_t previous_id = *old;
    pion_rc_inc(old);
    pion_mutex_set_and_unlock(mutex, (int64_t)(intptr_t)next);
    pion_rc_dec(next);
    atomic_store_explicit(&value_ready[id], 1, memory_order_release);
    /* The previous setter can still hold its caller reference after the
     * swap unlocks. Wait for that reference to be relinquished. */
    while (!atomic_load_explicit(&value_ready[previous_id], memory_order_acquire)) {
        PION_MC_JITTER();
    }
    assert(pion_hdr(old)->owner_tid == 0);
    assert(atomic_load_explicit(&pion_hdr(old)->shared_rc, memory_order_relaxed) == 1);
    *old = (uintptr_t)arg;
    pion_rc_dec(old);
    mc_thread_cleanup();
    return NULL;
}

#ifdef MC_REENTRY
static void mc_panic_expected(const char *msg, const char *file, int32_t line) {
    (void)file;
    (void)line;
    assert(msg == pion_error_message(offsetof(struct PionErrors, mutex_reentrant)));
    reentry_seen = 1;
    pthread_exit(NULL);
}

static void *reenter(void *arg) {
    mc_worker((uintptr_t)arg);
    (void)pion_mutex_lock(mutex);
    (void)pion_mutex_lock(mutex);
    assert(0 && "recursive lock returned");
    return NULL;
}
#endif

int main(void) {
    mc_setup();
    pion_enter_mt();
#ifdef MC_REENTRY
    mutex = pion_mutex_new(0, 0);
    pion_set_panic_hook(mc_panic_expected);
    mc_phase_threads(1);
    mc_join(mc_start(reenter, 1));
    assert(reentry_seen == 1);
#else
    void *scalar = pion_mutex_new(0, 0);
    assert(pion_mutex_lock(scalar) == 0);
    pion_mutex_set_and_unlock(scalar, 1);
    assert(pion_mutex_lock(scalar) == 1);
    pion_mutex_unlock(scalar);
    int64_t out = 0;
    assert(pion_mutex_try_lock(scalar, &out) == 1 && out == 1);
    out = 2;
    assert(pion_mutex_try_lock(scalar, &out) == -1 && out == 2);
    pion_mutex_set_held(scalar, 4);
    assert(pion_mutex_try_lock(scalar, &out) == -1 && out == 2);
    pion_mutex_set_and_unlock(scalar, 3);
    assert(pion_mutex_lock(scalar) == 3);
    pion_mutex_unlock(scalar);
    pion_rc_dec(scalar);

    for (uintptr_t id = 1; id <= 3; ++id) {
        values[id] = new_value();
        *values[id] = id;
        pion_rc_freeze(values[id]);
    }
    uint64_t *initial = new_value();
    *initial = 0;
    mutex = pion_mutex_new((int64_t)(intptr_t)initial, 1);
    pion_rc_dec(initial);
    atomic_store_explicit(&value_ready[0], 1, memory_order_relaxed);
    mc_phase_threads(3);
    pthread_t a = mc_start(replace, 1);
#ifdef __GENMC__
    /* Seed the slot with the first replacement, then explore all schedules
     * of two contending setters. TSan starts all three together. */
    mc_join(a);
#endif
    pthread_t b = mc_start(replace, 2);
    pthread_t c = mc_start(replace, 3);
#ifndef __GENMC__
    mc_join(a);
#endif
    mc_join(b);
    mc_join(c);
    pion_mutex_set(mutex, 0);
    pion_rc_dec(mutex);
    assert(atomic_load(&drops) == 4);
#endif
    mc_thread_cleanup();
    return 0;
}
