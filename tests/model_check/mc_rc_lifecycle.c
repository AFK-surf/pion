#include "mc_common.h"

typedef struct {
    unsigned written[2];
} Payload;

static Payload *shared;
static _Atomic int dropped;
static void *channel;

static void drop_payload(void *arg) {
    Payload *p = arg;
    assert(p->written[0] == 1 && p->written[1] == 1);
    assert(atomic_fetch_add_explicit(&dropped, 1, memory_order_relaxed) == 0);
}

static void *release_ref(void *arg) {
    uintptr_t id = (uintptr_t)arg;
    mc_worker(id);
    pion_rc_inc(shared);
    pion_rc_dec(shared);
    shared->written[id - 1] = 1;
    PION_MC_JITTER();
    pion_rc_dec(shared);
    return NULL;
}

static void *immortalize(void *arg) {
    mc_worker((uintptr_t)arg);
    pion_rc_immortalize(shared);
    return NULL;
}

static void *forward_refs(void *arg) {
    mc_worker((uintptr_t)arg);
    pion_rc_inc(shared);
    pion_rc_inc(shared);
    assert(pion_chan_send(channel, (int64_t)(intptr_t)shared) == 1);
    return NULL;
}

static void *receive_refs(void *arg) {
    mc_worker((uintptr_t)arg);
    int64_t bits;
    assert(pion_chan_recv(channel, &bits) == 1);
    assert((void *)(intptr_t)bits == shared);
    pion_rc_dec(shared);
    pion_rc_dec(shared);
    return NULL;
}

int main(void) {
    mc_setup();
    pion_enter_mt();
    shared = pion_alloc(sizeof(*shared), PION_TAG_STRUCT, drop_payload);
    pion_rc_freeze(shared);
    pion_rc_inc(shared);
    mc_phase_threads(2);
    pthread_t a = mc_start(release_ref, 1);
    pthread_t b = mc_start(release_ref, 2);
    mc_join(a);
    mc_join(b);
    assert(atomic_load(&dropped) == 1);
#if MC_MUTANT != 2
    PionArray *root = pion_arr_new(1, 1);
    void *child = pion_alloc(8, PION_TAG_STRUCT, NULL);
    pion_arr_push_owned(root, (int64_t)(intptr_t)child);
    pion_rc_freeze(root);
    shared = (Payload *)root;
    channel = pion_chan_new(1, 0); /* carries exactly the two manual references */
    mc_phase_threads(3);
    pthread_t i = mc_start(immortalize, 1);
    pthread_t f = mc_start(forward_refs, 2);
    pthread_t r = mc_start(receive_refs, 3);
    mc_join(i);
    mc_join(f);
    mc_join(r);
    assert(PION_HDR_IMMORTAL(pion_hdr(root)));
    assert(PION_HDR_IMMORTAL(pion_hdr(child)));
    uint32_t refs = atomic_load(&pion_hdr(root)->shared_rc);
    assert(refs >= 1 && refs <= 3);
    pion_rc_dec(channel);

    root = pion_arr_new(1, 1);
    child = pion_alloc(8, PION_TAG_STRUCT, NULL);
    pion_arr_push_owned(root, (int64_t)(intptr_t)child);
    pion_rc_freeze(root);
    shared = (Payload *)root;
    mc_phase_threads(2);
    a = mc_start(immortalize, 1);
    b = mc_start(immortalize, 2);
    mc_join(a);
    mc_join(b);
    assert(PION_HDR_IMMORTAL(pion_hdr(child)));
#endif
    mc_thread_cleanup();
    return 0;
}
