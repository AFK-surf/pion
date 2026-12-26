#include "mc_common.h"

#if defined(__GENMC__) && !defined(MC_OPEN_XFER) && !defined(MC_DRAIN)
#define MC_GENMC_CLOSE
#endif

static PionChannel *chan;
static int64_t items[2];
static _Atomic unsigned accepted[2], received[2], dropped[2];

static void drop_item(void *item) {
    assert(atomic_fetch_add_explicit(&dropped[*(unsigned *)item], 1,
                                     memory_order_relaxed) == 0);
}

static int64_t new_item(unsigned id) {
    unsigned *item = pion_alloc(sizeof(*item), PION_TAG_STRUCT, drop_item);
    *item = id;
    return (int64_t)(intptr_t)item;
}

static void publish_item(unsigned id) {
    int64_t item = items[id];
#ifdef MC_OPEN_XFER
    int32_t result = pion_chan_send(chan, item);
    assert(result == 1);
#else
    int32_t result = id == 0 ? pion_chan_send(chan, item) : pion_chan_try_send(chan, item);
#endif
    atomic_store_explicit(&accepted[id], result == 1, memory_order_relaxed);
    pion_rc_dec((void *)(intptr_t)item);
}

static void *send_item(void *arg) {
    unsigned id = (unsigned)(uintptr_t)arg;
    mc_worker(id + 1);
    publish_item(id);
    mc_thread_cleanup();
    return NULL;
}

static void *recv_item(void *arg) {
    mc_worker((uintptr_t)arg);
#ifdef MC_GENMC_CLOSE
    /* One model receiver can drain either of the two transferred items.
     * Native stress races two receivers against close. */
    const unsigned limit = 2;
#else
    const unsigned limit = 1;
#endif
    for (unsigned i = 0; i < limit; ++i) {
        int64_t item;
        int32_t result = pion_chan_recv(chan, &item);
#ifdef MC_OPEN_XFER
        assert(result == 1);
#else
        assert(result == 0 || result == 1);
        if (!result) break;
#endif
        unsigned *p = (void *)(intptr_t)item;
        assert(*p < 2);
        assert(atomic_fetch_add_explicit(&received[*p], 1, memory_order_relaxed) == 0);
        pion_rc_dec(p);
    }
    mc_thread_cleanup();
    return NULL;
}

static void *close_chan(void *arg) {
    mc_worker((uintptr_t)arg);
    pion_chan_close(chan);
    return NULL;
}

static void *send_after_drain(void *arg) {
    mc_worker((uintptr_t)arg);
    assert(pion_chan_send(chan, (int64_t)(uintptr_t)arg) == 1);
    return NULL;
}

static unsigned waiting_senders(void) {
    unsigned n = 0;
    pion_chan_mu_lock(&chan->mu);
    PionChanWaiter *first = chan->first[PION_CHAN_SEND];
    if (first) {
        PionChanWaiter *w = first;
        do {
            assert(w->next->before == w && n < 2);
            ++n;
            w = w->next;
        } while (w != first);
    }
    pion_chan_mu_unlock(&chan->mu);
    return n;
}

int main(void) {
    mc_setup();
    pion_enter_mt();
#ifdef MC_DRAIN
    /* Queue two senders behind a full channel before freeing any slots. */
    chan = pion_chan_new(MC_CAPACITY, 0);
    PionArray *out = pion_arr_new(MC_CAPACITY, 0);
    assert(pion_chan_try_send(chan, 10) == 1);
#if MC_CAPACITY == 2
    assert(pion_chan_try_send(chan, 11) == 1);
#endif
    mc_phase_threads(2);
    pthread_t a = mc_start(send_after_drain, 1);
    pthread_t b = mc_start(send_after_drain, 2);
#ifdef __GENMC__
    /* A failed assume would leave both senders waiting while the drain
     * thread is pruned. Wait for the real registrations instead. */
    while (atomic_load_explicit(&mc_registrations, memory_order_acquire) < 2) {}
    assert(waiting_senders() == 2);
#else
    mc_await(waiting_senders() == 2);
#endif
    assert(pion_chan_try_drain(chan, out, MC_CAPACITY) == MC_CAPACITY);
#if MC_CAPACITY == 1
    /* The drain filled the only slot. Receiving that value has to admit
     * the other sender, even if the first has not resumed. */
    assert(waiting_senders() == 1);
    int64_t first;
    assert(pion_chan_recv(chan, &first) == 1);
    assert(first == 1 || first == 2);
#endif
    /* Check the ring before a blocked join could be pruned by GenMC. */
    assert(waiting_senders() == 0);
    mc_join(a);
    mc_join(b);
    assert(chan->count == MC_CAPACITY);
#if MC_CAPACITY == 1
    int64_t second;
    assert(pion_chan_recv(chan, &second) == 1);
    assert(second == 3 - first);
#endif
    pion_rc_dec(out);
    pion_chan_close(chan);
#else
    chan = pion_chan_new(MC_CAPACITY, 1);
    for (unsigned id = 0; id < 2; ++id) {
        items[id] = new_item(id);
        pion_rc_freeze((void *)(intptr_t)items[id]);
    }
#ifdef MC_OPEN_XFER
    mc_phase_threads(4);
#else
    mc_phase_threads(5);
#endif
    pthread_t a = mc_start(send_item, 0);
#ifndef MC_GENMC_CLOSE
    pthread_t b = mc_start(send_item, 1);
#endif
    pthread_t r = mc_start(recv_item, 3);
#ifndef MC_GENMC_CLOSE
    pthread_t s = mc_start(recv_item, 4);
#endif
#ifndef MC_OPEN_XFER
    pthread_t c = mc_start(close_chan, 5);
#endif
#ifdef MC_GENMC_CLOSE
    /* Keep try_send concurrent with close without another model worker. */
    publish_item(1);
#endif
    mc_join(a);
    mc_join(r);
#ifndef MC_GENMC_CLOSE
    mc_join(b);
    mc_join(s);
#endif
#ifdef MC_OPEN_XFER
    assert(atomic_load(&received[0]) == 1 && atomic_load(&received[1]) == 1);
    pion_chan_close(chan);
#else
    mc_join(c);
#endif
    for (unsigned id = 0; id < 2; ++id) {
        assert(atomic_load(&received[id]) == atomic_load(&accepted[id]));
        assert(atomic_load(&dropped[id]) == 1);
    }
    assert(chan->closed && chan->count == 0);
#endif
    pion_rc_dec(chan);
    /* The process-wide pool normally survives until exit. All wakers have
     * joined, so GenMC can now check that every bed is back and idle. */
    while (g_chan_beds) {
        PionChanBed *bed = g_chan_beds;
        g_chan_beds = bed->next;
        pion_cv_destroy(&bed->cv);
        pion_mu_destroy(&bed->mu);
        pion_rt_free(bed);
    }
    mc_thread_cleanup();
    return 0;
}
