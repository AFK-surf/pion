#ifndef PION_THREAD_COMMON_H
#define PION_THREAD_COMMON_H

#include <errno.h>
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

/* `slot` is the storage of a one-element Array holding a `() -> Unit`
 * closure. Returns the closure, frozen and with a reference for the new
 * thread.
 *
 * The switch to multi-threaded mode is made here, on the starting thread and
 * before the new one exists: until it is made, RC, the allocator and Mutex
 * take their single-threaded paths, so if the new thread made it, the two
 * would race until then. */
static void *thread_claim(void *slot) {
    void *clo = *(void **)slot;
    pion_enter_mt();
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
 * can cross a `Channel[Int64]` inside `Pool`. The caller must hand every
 * packed token to either `pion_thread_run_task` or `pion_thread_drop_task`
 * exactly once. */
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

#endif
