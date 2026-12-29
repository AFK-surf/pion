/* std/thread C glue (POSIX). A handle is one malloc'd pthread_t, freed by
 * pion_thread_join or pion_thread_detach, whichever is called: a thread that
 * gets neither shows as a leak. The thread itself never touches it. */
#include <pthread.h>
#include <sched.h>
#if defined(__APPLE__)
#include <os/lock.h>
typedef os_unfair_lock tp_qmu_t;
#else
typedef pthread_mutex_t tp_qmu_t;
#endif
typedef pthread_mutex_t tp_mu_t;
typedef pthread_cond_t tp_cv_t;
#define TP_MU_INIT PTHREAD_MUTEX_INITIALIZER

#include "thread_common.h"

static void tp_qmu_init(tp_qmu_t *m) {
#if defined(__APPLE__)
    *m = OS_UNFAIR_LOCK_INIT;
#else
    (void)pthread_mutex_init(m, NULL);
#endif
}
static void tp_qmu_destroy(tp_qmu_t *m) {
#if defined(__APPLE__)
    (void)m;
#else
    (void)pthread_mutex_destroy(m);
#endif
}
static void tp_qmu_lock(tp_qmu_t *m) {
#if defined(__APPLE__)
    os_unfair_lock_lock(m);
#else
    (void)pthread_mutex_lock(m);
#endif
}
static void tp_qmu_unlock(tp_qmu_t *m) {
#if defined(__APPLE__)
    os_unfair_lock_unlock(m);
#else
    (void)pthread_mutex_unlock(m);
#endif
}
static void tp_mu_init(tp_mu_t *m) { (void)pthread_mutex_init(m, NULL); }
static void tp_mu_lock(tp_mu_t *m) { (void)pthread_mutex_lock(m); }
static void tp_mu_unlock(tp_mu_t *m) { (void)pthread_mutex_unlock(m); }
static void tp_cv_init(tp_cv_t *c) { (void)pthread_cond_init(c, NULL); }
static void tp_cv_wait(tp_cv_t *c, tp_mu_t *m) { (void)pthread_cond_wait(c, m); }
static void tp_cv_signal(tp_cv_t *c) { (void)pthread_cond_signal(c); }
static void tp_cv_broadcast(tp_cv_t *c) { (void)pthread_cond_broadcast(c); }
static void tp_yield(void) { (void)sched_yield(); }

static void *thread_main(void *clo) {
    thread_run(clo);
    return NULL;
}

/* The handle, or 0 with the error in `err`. */
int64_t pion_thread_start(void *slot, char *err) {
    pthread_t *h = malloc(sizeof(*h));
    if (!h) {
        thread_fail(ENOMEM, err);
        return 0;
    }
    void *clo = thread_claim(slot);
    pthread_attr_t attr;
    int e = pthread_attr_init(&attr);
    if (e == 0) {
        e = pthread_attr_setstacksize(&attr, PION_THREAD_STACK);
        if (e == 0) e = pthread_create(h, &attr, thread_main, clo);
        pthread_attr_destroy(&attr);
    }
    if (e != 0) {
        pion_rc_dec(clo);
        free(h);
        thread_fail(e, err);
        return 0;
    }
    return (int64_t)(intptr_t)h;
}

void pion_thread_join(int64_t handle) {
    pthread_t *h = (pthread_t *)(intptr_t)handle;
    pthread_join(*h, NULL);
    free(h);
}

/* The system frees the thread when it ends, or now if it has. */
void pion_thread_detach(int64_t handle) {
    pthread_t *h = (pthread_t *)(intptr_t)handle;
    pthread_detach(*h);
    free(h);
}

/* Unique among the threads alive, never 0. */
int64_t pion_thread_self(void) { return (int64_t)(intptr_t)pthread_self(); }
