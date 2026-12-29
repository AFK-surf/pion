/* std/thread C glue (Windows). A handle is the thread's HANDLE, closed by
 * pion_thread_join or pion_thread_detach, whichever is called. */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <process.h>

typedef SRWLOCK tp_qmu_t;
typedef SRWLOCK tp_mu_t;
typedef CONDITION_VARIABLE tp_cv_t;
#define TP_MU_INIT SRWLOCK_INIT

#include "thread_common.h"

static void tp_qmu_init(tp_qmu_t *m) { InitializeSRWLock(m); }
static void tp_qmu_destroy(tp_qmu_t *m) { (void)m; }
static void tp_qmu_lock(tp_qmu_t *m) { AcquireSRWLockExclusive(m); }
static void tp_qmu_unlock(tp_qmu_t *m) { ReleaseSRWLockExclusive(m); }
static void tp_mu_init(tp_mu_t *m) { InitializeSRWLock(m); }
static void tp_mu_lock(tp_mu_t *m) { AcquireSRWLockExclusive(m); }
static void tp_mu_unlock(tp_mu_t *m) { ReleaseSRWLockExclusive(m); }
static void tp_cv_init(tp_cv_t *c) { InitializeConditionVariable(c); }
static void tp_cv_wait(tp_cv_t *c, tp_mu_t *m) { (void)SleepConditionVariableSRW(c, m, INFINITE, 0); }
static void tp_cv_signal(tp_cv_t *c) { WakeConditionVariable(c); }
static void tp_cv_broadcast(tp_cv_t *c) { WakeAllConditionVariable(c); }
static void tp_yield(void) { SwitchToThread(); }

static unsigned __stdcall thread_main(void *clo) {
    thread_run(clo);
    return 0;
}

/* The handle, or 0 with the error in `err`. */
int64_t pion_thread_start(void *slot, char *err) {
    void *clo = thread_claim(slot);
    /* Reserve, not commit, the stack. */
    uintptr_t h = _beginthreadex(NULL, PION_THREAD_STACK, thread_main, clo,
                                 STACK_SIZE_PARAM_IS_A_RESERVATION, NULL);
    if (h == 0) {
        int e = errno;
        pion_rc_dec(clo);
        thread_fail(e, err);
        return 0;
    }
    return (int64_t)h;
}

void pion_thread_join(int64_t handle) {
    WaitForSingleObject((HANDLE)(intptr_t)handle, INFINITE);
    CloseHandle((HANDLE)(intptr_t)handle);
}

/* The system frees the thread when it ends, or now if it has. */
void pion_thread_detach(int64_t handle) {
    CloseHandle((HANDLE)(intptr_t)handle);
}

/* Unique among the threads alive, never 0. */
int64_t pion_thread_self(void) { return (int64_t)GetCurrentThreadId(); }
