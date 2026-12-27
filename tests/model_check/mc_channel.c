#if defined(MC_REPARK) || defined(MC_LOOK_TIMEOUT) || defined(MC_LOOK_CLOSE)
#define MC_LOOK
#endif
#if defined(MC_LOOK) || defined(MC_HANDOFF) || defined(MC_EXPIRE)
#define PION_CHAN_TEST_GAPS
#endif
#if defined(MC_LOOK_TIMEOUT) || defined(MC_EXPIRE)
static _Thread_local int clock_us;
#define PION_CHAN_NOW() clock_us
#endif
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

static void *send_one(void *arg) {
    mc_worker((uintptr_t)arg);
    assert(pion_chan_send(chan, (int64_t)(uintptr_t)arg) == 1);
    return NULL;
}

#ifdef PION_CHAN_TEST_GAPS
static _Atomic int ready;
static int result;
#ifndef MC_EXPIRE
static _Atomic int resume;
static int parks;
#endif

void pion_test_chan_gap(int at) {
#ifdef MC_EXPIRE
    /* An early wake leaves half a millisecond for the second wait. */
    if (at == CHAN_BEFORE_PARK) {
        assert(clock_us < 1000);
        clock_us += 500;
    }
    if (at == CHAN_TIMED_OUT) {
        assert(clock_us == 1000);
        ready = 1;
    }
#else
    if (at == CHAN_BEFORE_PARK) {
        ready = ++parks;
#ifdef MC_LOOK_TIMEOUT
        if (parks > 2) {
            /* An early return at 1999 us leaves one microsecond. */
            assert(parks <= 4);
            clock_us = parks == 3 ? 1999 : 2000;
            return;
        }
        while (resume < parks) {}
#else
        if (parks == 1) while (!resume) {}
#endif
    }
#ifdef MC_LOOK_TIMEOUT
    /* Include time outside the OS wait, even if got was already set. */
    if (at == CHAN_RETURNING && parks <= 2) clock_us += parks == 1 ? 1250 : 500;
    if (at == CHAN_TIMED_OUT) assert(clock_us == 2000);
#endif
#endif
}

static void *recv_one(void *arg) {
    mc_worker((uintptr_t)arg);
    int64_t v = -1;
#ifdef MC_EXPIRE
    result = pion_chan_recv_timeout(chan, 1, &v);
    assert(result == -1 || result == MC_EXPIRE);
    assert(v == (result == 1 ? 1 : -1));
#elif defined(MC_LOOK_TIMEOUT)
    result = pion_chan_recv_timeout(chan, 2, &v);
    assert(result == -1 && v == -1 && parks == 4 && clock_us == 2000);
#else
    result = pion_chan_recv(chan, &v);
#ifdef MC_REPARK
    assert(result == 1 && v == 2);
#elif defined(MC_LOOK_CLOSE)
    assert(result == 0 || result == 1);
    assert(v == (result ? 1 : -1));
#else
    assert(result == 1 && v == 1);
#endif
#endif
    mc_thread_cleanup();
    return NULL;
}
#endif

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
#ifdef MC_SPIN
    chan = pion_chan_new(1, 0);
    mc_phase_threads(1);
    pthread_t a = mc_start(send_one, 1);
    int64_t v;
    assert(pion_chan_recv(chan, &v) == 1 && v == 1);
    mc_join(a);
    pion_chan_close(chan);
#elif defined(PION_CHAN_TEST_GAPS)
#ifdef MC_LOOK
    chan = pion_chan_new(2, 0); /* One send leaves room for another. */
#else
    chan = pion_chan_new(1, 0);
#endif
    mc_phase_threads(1);
    pthread_t r = mc_start(recv_one, 1);
    while (!ready) {}
#ifdef MC_EXPIRE
    /* Race an expired receiver for the channel lock. A send that loses
     * the race must leave its value in the ring, exactly once. */
    if (MC_EXPIRE) assert(pion_chan_send(chan, 1) == 1);
    else pion_chan_close(chan);
    mc_join(r);
    if (MC_EXPIRE && result == -1) {
        int64_t v;
        assert(pion_chan_recv_timeout(chan, 0, &v) == 1 && v == 1);
    }
#else
    assert(pion_chan_send(chan, 1) == 1);
    int64_t v = -1;
#ifdef MC_HANDOFF
    /* The send filled the ring. The waiter already owns the value. */
    assert(pion_chan_recv_timeout(chan, 0, &v) == -1 && v == -1);
    resume = 1;
    mc_join(r);
#elif defined(MC_LOOK_CLOSE)
    /* Race the awakened receiver back to the still-buffered value. */
    resume = 1;
    pion_chan_close(chan);
    int polled = pion_chan_recv_timeout(chan, 0, &v);
    mc_join(r);
    assert(polled == 1 - result && v == (polled ? 1 : -1));
#else
    /* Take the value before the receiver returns to the ring. */
    assert(pion_chan_recv_timeout(chan, 0, &v) == 1 && v == 1);
    resume = 1;
#if defined(MC_REPARK) && defined(__GENMC__)
    /* Wait for the real condition-variable registration on the retry. */
    while (!atomic_load_explicit(&mc_registrations, memory_order_acquire)) {}
#else
    while (ready < 2) {}
#endif
    assert(pion_chan_send(chan, 2) == 1);
#ifdef MC_LOOK_TIMEOUT
    assert(pion_chan_recv_timeout(chan, 0, &v) == 1 && v == 2);
    resume = 2;
#endif
    mc_join(r);
#endif
#endif
    assert(!chan->count && !chan->first[PION_CHAN_RECV]);
    pion_chan_close(chan);
#elif defined(MC_DRAIN)
    /* Queue two senders behind a full channel before freeing any slots. */
    chan = pion_chan_new(MC_CAPACITY, 0);
    PionArray *out = pion_arr_new(MC_CAPACITY, 0);
    assert(pion_chan_try_send(chan, 10) == 1);
#if MC_CAPACITY == 2
    assert(pion_chan_try_send(chan, 11) == 1);
#endif
    mc_phase_threads(2);
    pthread_t a = mc_start(send_one, 1);
    pthread_t b = mc_start(send_one, 2);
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
