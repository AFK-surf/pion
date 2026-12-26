/* POSIX interleavings adapted from the aio Channel tests. Only the
 * PION_CHAN_TEST_GAPS build calls into this file. */
#define _POSIX_C_SOURCE 200809L
#define _DEFAULT_SOURCE 1
#ifdef __APPLE__
#define _DARWIN_C_SOURCE
#endif

#include "pion_rt.h"
#include "test_chan.h"
#include <assert.h>
#include <pthread.h>
#include <sched.h>
#include <signal.h>
#include <stdio.h>
#include <unistd.h>
#ifdef __linux__
#include <sys/mman.h>
#endif

typedef struct {
    void *ch;
    int64_t value, ms;
    int result;
} Call;

/* Set the callback before starting workers and clear it after joining them.
 * CHAN_QUEUED runs under the channel lock and must never block. */
static void (*pause_at)(int);
static _Atomic int waiting, parks;
void pion_test_chan_gap(int at) {
    if (at == CHAN_QUEUED) ++waiting;
    if (at == CHAN_RETURNING) --waiting;
    if (at == CHAN_BEFORE_PARK) ++parks;
    if (pause_at) pause_at(at);
}

int pion_test_chan_waiting(void) { return waiting; }

static void *send_one(void *arg) {
    Call *a = arg;
    a->result = pion_chan_send(a->ch, a->value);
    return NULL;
}

static void *receive_one(void *arg) {
    Call *a = arg;
    a->result = a->ms ? pion_chan_recv_timeout(a->ch, a->ms, &a->value)
                      : pion_chan_recv(a->ch, &a->value);
    return NULL;
}

static pthread_t start(void *(*fn)(void *), void *p) {
    pthread_t t;
    assert(pthread_create(&t, NULL, fn, p) == 0);
    return t;
}

static void join(pthread_t t) {
    assert(pthread_join(t, NULL) == 0);
}

static _Atomic int held, release;
static int stop_at;

static void hold_once(int at) {
    if (at == stop_at && !atomic_exchange(&held, 1)) {
        while (!release) sched_yield();
    }
}

static void hold_next(int at) {
    held = release = 0;
    stop_at = at;
    pause_at = hold_once;
}

/* A delayed first receiver must not delay delivery to the next one. */
static void t_in_time(void) {
    void *ch = pion_chan_new(4, 0);
    Call a = {.ch = ch}, b = {.ch = ch, .ms = INT64_MAX};
    hold_next(CHAN_RETURNING);
    pthread_t first = start(receive_one, &a);
    while (waiting != 1) sched_yield();
    pthread_t second = start(receive_one, &b);
    while (waiting != 2) sched_yield();
    assert(pion_chan_send(ch, 1) == 1);
    while (!held) sched_yield();
    assert(pion_chan_send(ch, 2) == 1);
    join(second);
    assert(b.result == 1 && (b.value == 1 || b.value == 2));
    release = 1;
    join(first);
    assert(a.result == 1 && a.value == 3 - b.value);
    pause_at = NULL;
    pion_rc_dec(ch);
}

/* The timer expired but the waiter has not taken the lock to unlink yet. */
static void t_just_then(void) {
    enum { SEND, CLOSE, STEAL };
    for (int action = SEND; action <= STEAL; ++action) {
        void *ch = pion_chan_new(4, 0);
        Call a = {.ch = ch, .ms = 1, .value = -5};
        hold_next(CHAN_TIMED_OUT);
        pthread_t t = start(receive_one, &a);
        while (!held) sched_yield();
        int before = parks;
        if (action == CLOSE) pion_chan_close(ch);
        else assert(pion_chan_send(ch, 9) == 1);
        if (action == STEAL) {
            int64_t v;
            assert(pion_chan_recv_timeout(ch, 0, &v) == 1 && v == 9);
        }
        release = 1;
        join(t);
        assert(a.result == (action == SEND ? 1 : action == CLOSE ? 0 : -1));
        assert(a.value == (action == SEND ? 9 : -5));
        assert(parks == before); /* Losing the value cannot restart the timer. */
        pause_at = NULL;
        pion_rc_dec(ch);
    }
}

/* The first receiver is notified but cannot run. A refill must notify the
 * second receiver, and close must let it consume an already buffered value. */
static void t_sleeping_receivers(void) {
    enum { RECV, DRAIN, CLOSE };
    for (int action = RECV; action <= CLOSE; ++action) {
        void *ch = pion_chan_new(1, 0);
        Call a = {.ch = ch, .value = -1}, b = {.ch = ch}, s = {.ch = ch, .value = 2};
        hold_next(CHAN_BEFORE_PARK);
        pthread_t first = start(receive_one, &a);
        while (!held) sched_yield();
        pthread_t second = start(receive_one, &b);
        while (waiting != 2) sched_yield();
        assert(pion_chan_try_send(ch, 1) == 1);
        pthread_t sender = start(send_one, &s);
        while (waiting != 3) sched_yield();
        if (action == RECV) {
            int64_t v;
            assert(pion_chan_recv_timeout(ch, 0, &v) == 1 && v == 1);
        } else if (action == DRAIN) {
            PionArray *out = pion_arr_new(1, 0);
            assert(pion_chan_try_drain(ch, out, 1) == 1 && pion_arr_get(out, 0) == 1);
            pion_rc_dec(out);
        } else {
            pion_chan_close(ch);
        }
        join(sender);
        join(second);
        assert(s.result == (action != CLOSE));
        assert(b.result == 1 && b.value == (action == CLOSE ? 1 : 2));
        pion_chan_close(ch);
        release = 1;
        join(first);
        assert(!a.result && a.value == -1);
        pause_at = NULL;
        pion_rc_dec(ch);
    }
}

#ifdef __linux__
enum { STACK_BYTES = 1 << 20 };
static pthread_t sleeper;
static void *stack;

static void unmap_before_wake(int at) {
    if (at == CHAN_BEFORE_PARK) {
        held = 1;
        while (!release) sched_yield();
    } else if (at == CHAN_BEFORE_WAKE) {
        /* got has been published. The wait syscall will see the new value
         * and return without sleeping. Remove the stack before FUTEX_WAKE. */
        release = 1;
        join(sleeper);
        assert(munmap(stack, STACK_BYTES) == 0);
    }
}

static void t_stack_gone(void) {
    void *ch = pion_chan_new(1, 0);
    Call a = {.ch = ch};
    pthread_attr_t attr;
    held = release = 0;
    pause_at = unmap_before_wake;
    stack = mmap(NULL, STACK_BYTES, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    assert(stack != MAP_FAILED);
    assert(pthread_attr_init(&attr) == 0);
    assert(pthread_attr_setstack(&attr, stack, STACK_BYTES) == 0);
    assert(pthread_create(&sleeper, &attr, receive_one, &a) == 0);
    assert(pthread_attr_destroy(&attr) == 0);
    while (!held) sched_yield();
    assert(pion_chan_try_send(ch, 5) == 1);
    assert(release && a.result == 1 && a.value == 5);
    pause_at = NULL;
    pion_rc_dec(ch);
}
#endif

_Static_assert(ATOMIC_INT_LOCK_FREE == 2, "a signal handler needs lock-free atomics");
static _Atomic int interrupted;
static void on_signal(int sig) {
    (void)sig;
    interrupted = 1;
}

static void t_signal(void) {
    void *ch = pion_chan_new(1, 0);
    Call a = {.ch = ch, .ms = 3600000};
    struct sigaction action = {.sa_handler = on_signal}, old;
    sigset_t mask, saved;
    sigemptyset(&action.sa_mask);
    sigemptyset(&mask);
    sigaddset(&mask, SIGUSR2);
    assert(sigaction(SIGUSR2, &action, &old) == 0);
    assert(pthread_sigmask(SIG_UNBLOCK, &mask, &saved) == 0);
    interrupted = parks = 0;
    pthread_t t = start(receive_one, &a);
    while (!parks) sched_yield();
#ifdef __linux__
    /* Interrupted futex waits must retry without reporting a timeout. */
    while (parks < 3) {
        assert(pthread_kill(t, SIGUSR2) == 0);
        sched_yield();
    }
#else
    /* A condition wait may resume internally after a signal. */
    assert(pthread_kill(t, SIGUSR2) == 0);
    while (!interrupted) sched_yield();
#endif
    assert(pion_chan_send(ch, 7) == 1);
    join(t);
    assert(pthread_sigmask(SIG_SETMASK, &saved, NULL) == 0);
    assert(sigaction(SIGUSR2, &old, NULL) == 0);
    assert(interrupted && a.result == 1 && a.value == 7);
    pion_rc_dec(ch);
}

static void t_each_once(void) {
    enum { N = 12 };
    void *ch = pion_chan_new(N, 0);
    Call a[N];
    pthread_t t[N];
    for (int i = 0; i < N; ++i) {
        a[i] = (Call){.ch = ch};
        t[i] = start(receive_one, &a[i]);
        while (waiting != i + 1) sched_yield();
    }
    for (int i = 0; i < N; ++i) assert(pion_chan_send(ch, i) == 1);
    int taken[N] = {0};
    for (int i = 0; i < N; ++i) {
        join(t[i]);
        assert(a[i].result == 1 && a[i].value >= 0 && a[i].value < N);
        assert(!taken[a[i].value]);
        taken[a[i].value] = 1;
    }
    pion_rc_dec(ch);
}

static void t_all_woken(void) {
    enum { N = 24 };
    for (int send = 0; send <= 1; ++send) {
        void *ch = pion_chan_new(1, 0);
        Call a[N];
        pthread_t t[N];
        if (send) assert(pion_chan_send(ch, 1) == 1);
        for (int i = 0; i < N; ++i) {
            a[i] = (Call){.ch = ch, .result = -1, .ms = !send && (i & 1) ? INT64_MAX : 0};
            t[i] = start(send ? send_one : receive_one, &a[i]);
        }
        while (waiting != N) sched_yield();
        pion_chan_close(ch);
        for (int i = 0; i < N; ++i) {
            join(t[i]);
            assert(a[i].result == 0);
        }
        pion_rc_dec(ch);
    }
}

/* A drain must refill all four slots before any of the six senders runs. */
static void t_drain(void) {
    enum { ROOM = 4, N = 6 };
    void *ch = pion_chan_new(ROOM, 0);
    PionArray *a = pion_arr_new(0, 0);
    pthread_t t[N];
    Call s[N];
    for (int i = 0; i < ROOM; ++i) assert(pion_chan_send(ch, i) == 1);
    for (int i = 0; i < N; ++i) {
        s[i] = (Call){.ch = ch, .value = i + ROOM};
        t[i] = start(send_one, &s[i]);
        while (waiting != i + 1) sched_yield();
    }
    assert(pion_chan_try_drain(ch, a, 100) == ROOM);
    assert(pion_chan_try_send(ch, -1) == -1);
    assert(pion_chan_try_drain(ch, a, 3) == 3);
    assert(pion_chan_try_drain(ch, a, 100) == N - 3);
    for (int i = 0; i < N; ++i) {
        join(t[i]);
        assert(s[i].result == 1);
    }
    for (int i = 0; i < ROOM + N; ++i) assert(pion_arr_get(a, i) == i);
    pion_rc_dec(a);
    pion_rc_dec(ch);
}

enum { SENDERS = 6, RECEIVERS = 6, EACH = 3000 };
static void *batch;
static _Atomic int sending;
static _Atomic unsigned char seen[SENDERS][EACH];

static void *produce(void *p) {
    int64_t id = (intptr_t)p;
    for (int i = 0; i < EACH; ++i) {
        int64_t value = (id << 32) | i;
        if ((i ^ id) & 3) {
            assert(pion_chan_send(batch, value) == 1);
        } else {
            int32_t r;
            while ((r = pion_chan_try_send(batch, value)) == -1) sched_yield();
            assert(r == 1);
        }
    }
    if (atomic_fetch_sub(&sending, 1) == 1) pion_chan_close(batch);
    return NULL;
}

static void *consume(void *p) {
    int mode = (int)(intptr_t)p % 3;
    int next[SENDERS] = {0};
    PionArray *a = pion_arr_new(5, 0);
    for (unsigned i = 0;; ++i) {
        int64_t v;
        int32_t r = mode == 1 ? pion_chan_recv_timeout(batch, i % 7 ? 1 : 0, &v)
                              : pion_chan_recv(batch, &v);
        if (!r) break;
        if (r < 0) continue;
        if (mode == 2) (void)pion_chan_try_drain(batch, a, 5);
        for (int k = -1; k < a->len; ++k) {
            uint64_t x = (uint64_t)(k < 0 ? v : pion_arr_get(a, k));
            uint32_t id = (uint32_t)(x >> 32), seq = (uint32_t)x;
            assert(id < SENDERS && seq < EACH && seq >= (unsigned)next[id]);
            next[id] = (int)seq + 1;
            assert(!atomic_exchange(&seen[id][seq], 1));
        }
        pion_arr_clear(a);
    }
    pion_rc_dec(a);
    return NULL;
}

static void t_batch(int cap) {
    pthread_t t[SENDERS + RECEIVERS];
    batch = pion_chan_new(cap, 0);
    sending = SENDERS;
    for (int i = 0; i < SENDERS; ++i) t[i] = start(produce, (void *)(intptr_t)i);
    for (int i = 0; i < RECEIVERS; ++i) t[SENDERS + i] = start(consume, (void *)(intptr_t)i);
    for (int i = 0; i < SENDERS + RECEIVERS; ++i) join(t[i]);
    for (int i = 0; i < SENDERS; ++i) {
        for (int k = 0; k < EACH; ++k) assert(atomic_exchange(&seen[i][k], 0));
    }
    assert(!waiting);
    pion_rc_dec(batch);
}

void pion_test_chan_gaps(void) {
    assert(!waiting);
    t_in_time();
    t_just_then();
    t_sleeping_receivers();
#ifdef __linux__
    t_stack_gone();
#endif
    t_signal();
    t_each_once();
    t_all_woken();
    t_drain();
    t_batch(1);
    t_batch(2);
    t_batch(17);
    t_batch(0);
    puts("[PASS] chan_gaps (handoff, timeout races, late wake, signals, FIFO, close, drain, 6P6C)");
}
