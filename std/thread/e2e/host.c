/* A C program with its own `main` over the Pion library in lib/. Built twice:
 * with -DREFUSE it also replaces the system call that creates a thread by one
 * that always fails, so that `thread::start` returns Err. */
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#ifdef _WIN32
#ifndef REFUSE
#include <process.h>
#endif
#include <windows.h>
#else
#include <pthread.h>
#endif

int32_t lib_churn(int32_t n);
void lib_start(void);
void lib_send(int32_t v);
void lib_busy(int32_t n);
int32_t lib_stop(void);
int32_t lib_detached(int32_t n);
int32_t lib_dropped(int32_t n);
int32_t lib_refused(int32_t n);
void lib_join_self(void);
void lib_join_detached(void);

#ifdef REFUSE
#ifdef _WIN32
uintptr_t __cdecl _beginthreadex(void *security, unsigned stack, unsigned(__stdcall *run)(void *), void *arg,
                                 unsigned flags, unsigned *id) {
    (void)security, (void)stack, (void)run, (void)arg, (void)flags, (void)id;
    errno = EAGAIN;
    return 0;
}
/* The name under which the glue, whose header says `dllimport`, looks for it. */
uintptr_t(__cdecl *__imp__beginthreadex)(void *, unsigned, unsigned(__stdcall *)(void *), void *, unsigned,
                                         unsigned *) = _beginthreadex;
#else
int pthread_create(pthread_t *restrict t, const pthread_attr_t *restrict attr, void *(*run)(void *),
                   void *restrict arg) {
    (void)t, (void)attr, (void)run, (void)arg;
    return EAGAIN;
}
#endif
int main(void) {
    int32_t codes = lib_refused(100);
    if (codes != 100 * EAGAIN) {
        fprintf(stderr, "refused: got %d, want %d\n", (int)codes, 100 * EAGAIN);
        return 1;
    }
    puts("refused ok");
    return 0;
}
#else

static void second_thread_body(void) {
    lib_start();
    lib_send(100);
}
#ifdef _WIN32
static unsigned __stdcall second_thread(void *arg) {
    (void)arg;
    second_thread_body();
    return 0;
}
static void on_second_thread(void) {
    HANDLE t = (HANDLE)_beginthreadex(NULL, 0, second_thread, NULL, 0, NULL);
    if (!t) abort();
    WaitForSingleObject(t, INFINITE);
    CloseHandle(t);
}
#else
static void *second_thread(void *arg) {
    (void)arg;
    second_thread_body();
    return NULL;
}
static void on_second_thread(void) {
    pthread_t t;
    if (pthread_create(&t, NULL, second_thread, NULL) != 0) abort();
    pthread_join(t, NULL);
}
#endif

static void expect(const char *what, int32_t got, int32_t want) {
    if (got == want) return;
    fprintf(stderr, "%s: got %d, want %d\n", what, (int)got, (int)want);
    exit(1);
}

int main(int argc, char **argv) {
    const char *mode = argc > 1 ? argv[1] : "";
    int32_t n = argc > 2 ? atoi(argv[2]) : 0;
    if (strcmp(mode, "churn") == 0) {
        expect("churn", lib_churn(n), 2 * n);
    } else if (strcmp(mode, "restart") == 0) {
        lib_start();
        lib_send(2);
        lib_send(3);
        expect("first run", lib_stop(), 5);
        lib_start();
        lib_send(10);
        expect("second run", lib_stop(), 15);
        /* Started from a thread of the host that has ended by the time another
         * stops it. */
        on_second_thread();
        expect("started elsewhere", lib_stop(), 115);
    } else if (strcmp(mode, "detached") == 0) {
        expect("detached", lib_detached(n), n);
    } else if (strcmp(mode, "dropped") == 0) {
        expect("dropped", lib_dropped(n), n);
    } else if (strcmp(mode, "running") == 0) {
        lib_start();
        lib_send(1);
        return 3; /* without waiting for the worker */
    } else if (strcmp(mode, "busy") == 0) {
        lib_busy(n);
        return 3; /* while the workers allocate, free and lock */
    } else if (strcmp(mode, "join-self") == 0) {
        lib_join_self();
    } else if (strcmp(mode, "join-detached") == 0) {
        lib_join_detached();
    } else {
        fprintf(stderr, "unknown mode '%s'\n", mode);
        return 2;
    }
    printf("%s ok\n", mode);
    return 0;
}
#endif
