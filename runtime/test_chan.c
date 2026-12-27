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
 * CHAN_CROWDED and CHAN_QUEUED run under the lock and must never block. */
static void (*pause_at)(int);
static _Atomic int waiting, parks;
static _Thread_local int64_t clock_us;

int64_t pion_test_chan_now(void) {
    return clock_us ? clock_us : pion_clock_monotonic_us();
}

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

/* After two receivers overlapped, feed a lone receiver as it parks.
 * Observe the channel policy independently of CPU affinity and the
 * calling thread's own adaptive spin backoff. */
static void *solo_ch;
static int skipped;
static void feed_solo(int at) {
    if (at == CHAN_CROWDED) ++skipped;
    if (at == CHAN_BEFORE_PARK) assert(pion_chan_send(solo_ch, 7) == 1);
}

static void check_solo_waits(void *ch) {
    solo_ch = ch;
    skipped = 0;
    pause_at = feed_solo;
    /* Later single waits must not re-enable spinning on this channel. */
    for (int i = 1; i <= 128; ++i) {
        int64_t v = -1;
        assert(pion_chan_recv(ch, &v) == 1 && v == 7);
        assert(skipped == i);
    }
    pause_at = NULL;
}

/* Hold the first receiver past the point where it stops spinning. The
 * other receiver must be able to take the oldest value, even on close. */
static void t_in_time(void) {
    for (int closes = 0; closes <= 1; ++closes) {
        void *ch = pion_chan_new(4, 0);
        Call a = {.ch = ch}, b = {.ch = ch, .ms = INT64_MAX};
        hold_next(CHAN_BEFORE_PARK);
        pthread_t first = start(receive_one, &a);
        while (!held) sched_yield();
        pthread_t second = start(receive_one, &b);
        while (waiting != 2) sched_yield();
        assert(pion_chan_send(ch, 1) == 1);
        if (closes) pion_chan_close(ch);
        else assert(pion_chan_send(ch, 2) == 1);
        join(second);
        assert(b.result == 1 && b.value == 1);
        release = 1;
        join(first);
        assert(a.result == !closes && a.value == (closes ? 0 : 2));
        pause_at = NULL;
        if (!closes) check_solo_waits(ch);
        pion_rc_dec(ch);
    }
}

static void hold_pair(int at) {
    if (at == CHAN_BEFORE_PARK && ++held <= 2) {
        while (!release) sched_yield();
    }
}

/* Hold the two receivers woken by sends 1 and 2. A third receiver and
 * a sender are then queued on opposite sides of a full ring. Either
 * close or admitting the sender must wake both, without help from the
 * first two receivers. */
static void t_full(void) {
    for (int closes = 0; closes <= 1; ++closes) {
        void *ch = pion_chan_new(2, 0);
        Call a = {.ch = ch}, b = {.ch = ch}, r = {.ch = ch};
        Call s = {.ch = ch, .value = 3};
        held = release = 0;
        pause_at = hold_pair;
        pthread_t first = start(receive_one, &a);
        pthread_t second = start(receive_one, &b);
        while (held != 2) sched_yield();
        pthread_t third = start(receive_one, &r);
        while (waiting != 3) sched_yield();
        assert(pion_chan_try_send(ch, 1) == 1);
        assert(pion_chan_try_send(ch, 2) == 1);
        assert(pion_chan_try_send(ch, 3) == -1);
        pthread_t sender = start(send_one, &s);
        while (waiting != 4) sched_yield();
        if (closes) {
            pion_chan_close(ch);
        } else {
            int64_t v = -1;
            assert(pion_chan_recv_timeout(ch, 0, &v) == 1 && v == 1);
        }
        join(sender);
        join(third);
        assert(s.result == !closes);
        assert(r.result == 1 && r.value == (closes ? 1 : 2));
        if (!closes) pion_chan_close(ch);
        release = 1;
        join(first);
        join(second);
        assert(a.result + b.result == 1 && a.value + b.value == (closes ? 2 : 3));
        pause_at = NULL;
        pion_rc_dec(ch);
    }
}

/* Force a send and a competing poll between each registration and park.
 * Time passes both in the wait and on the way back to the ring. */
static void *timed_ch;
static int attempts;
static void steal(int at) {
    if (at == CHAN_BEFORE_PARK) {
        assert(attempts < 3);
        int64_t v = -1;
        assert(pion_chan_send(timed_ch, ++attempts) == 1);
        assert(pion_chan_recv_timeout(timed_ch, 0, &v) == 1 && v == attempts);
        clock_us += attempts == 1 ? 1250 : 250;
    } else if (at == CHAN_RETURNING) {
        clock_us += attempts == 3 ? 50 : 100;
    }
}

static void t_timeout_after_steal(void) {
    timed_ch = pion_chan_new(2, 0);
    clock_us = 1;
    attempts = 0;
    pause_at = steal;
    int64_t v = -5;
    assert(pion_chan_recv_timeout(timed_ch, 2, &v) == -1);
    assert(attempts == 3 && clock_us == 2001 && !waiting && v == -5);
    pause_at = NULL;
    clock_us = 0;
    pion_rc_dec(timed_ch);
}

/* The timer expired but the waiter has not taken the lock to unlink yet. */
static void t_just_then(void) {
    for (int closes = 0; closes <= 1; ++closes) {
        void *ch = pion_chan_new(4, 0);
        Call a = {.ch = ch, .ms = 1, .value = -5};
        hold_next(CHAN_TIMED_OUT);
        pthread_t t = start(receive_one, &a);
        while (!held) sched_yield();
        if (closes) pion_chan_close(ch);
        else assert(pion_chan_send(ch, 9) == 1);
        release = 1;
        join(t);
        assert(a.result == !closes && a.value == (closes ? -5 : 9));
        pause_at = NULL;
        pion_rc_dec(ch);
    }
}

#ifdef __linux__
/* No signal or sender: the kernel timeout must end this park. */
static void t_timeout_once(void) {
    void *ch = pion_chan_new(1, 0);
    int64_t v = -1;
    int before = parks;
    assert(pion_chan_recv_timeout(ch, 1, &v) == -1);
    assert(parks == before + 1 && !waiting && v == -1);
    pion_rc_dec(ch);
}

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
    unsigned seen = 0;
    for (int i = 0; i < N; ++i) {
        join(t[i]);
        assert(a[i].result == 1 && a[i].value >= 0 && a[i].value < N);
        seen |= 1u << a[i].value;
    }
    assert(seen == (1u << N) - 1);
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
    t_full();
    t_timeout_after_steal();
    t_just_then();
#ifdef __linux__
    t_timeout_once();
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
