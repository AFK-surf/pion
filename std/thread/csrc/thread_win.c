/* std/thread C glue (Windows). A handle is the thread's HANDLE, closed by
 * pion_thread_join or pion_thread_detach, whichever is called. */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <process.h>

#include "thread_common.h"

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
