/* std/thread C glue (POSIX). A handle is one malloc'd pthread_t, freed by
 * pion_thread_join or pion_thread_detach, whichever is called: a thread that
 * gets neither shows as a leak. The thread itself never touches it. */
#include <pthread.h>

#include "thread_common.h"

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
