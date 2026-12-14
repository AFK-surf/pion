/* std/proc test-only helpers (POSIX), linked only by `pionc test std/proc`
 * (`[link.test.<os>]`): `test` blocks have no `World`, so the fixtures (a
 * private temporary directory, files with given modes, the process
 * environment, signal dispositions) come from here. */
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#ifdef __APPLE__
#ifndef _DARWIN_C_SOURCE
#define _DARWIN_C_SOURCE
#endif
#endif
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <pthread.h>
#include <unistd.h>

/* A new private directory under $TMPDIR (or /tmp); malloc'd, NULL on error. */
char *pion_proc_test_mkdtemp(const char *tag) {
    const char *base = getenv("TMPDIR");
    if (!base || !base[0]) base = "/tmp";
    size_t n = strlen(base) + strlen(tag) + 32;
    char *p = (char *)malloc(n);
    if (!p) return NULL;
    snprintf(p, n, "%s/pion-proc-%s-XXXXXX", base, tag);
    if (!mkdtemp(p)) {
        free(p);
        return NULL;
    }
    return p;
}

/* Creates / truncates `path` with `len` bytes of `data` and mode `mode`. */
int32_t pion_proc_test_write(const char *path, const uint8_t *data, int32_t len, int32_t mode) {
    int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, (mode_t)mode);
    if (fd < 0) return -1;
    ssize_t off = 0;
    while (off < len) {
        ssize_t w = write(fd, data + off, (size_t)(len - off));
        if (w < 0) {
            if (errno == EINTR) continue;
            close(fd);
            return -1;
        }
        off += w;
    }
    close(fd);
    return chmod(path, (mode_t)mode) == 0 ? 0 : -1;
}

int32_t pion_proc_test_mkdir(const char *path) {
    return mkdir(path, 0755) == 0 ? 0 : -1;
}

/* Removes a file or an empty directory. */
int32_t pion_proc_test_remove(const char *path) {
    return remove(path) == 0 ? 0 : -1;
}

int32_t pion_proc_test_exists(const char *path) {
    struct stat st;
    return lstat(path, &st) == 0 ? 1 : 0;
}

/* setenv(key, value), or unsetenv(key) when `unset`. */
int32_t pion_proc_test_setenv(const char *key, const char *value, int32_t unset) {
    return (unset ? unsetenv(key) : setenv(key, value, 1)) == 0 ? 0 : -1;
}

/* The current value of `key` (malloc'd copy), NULL when unset. */
char *pion_proc_test_getenv(const char *key) {
    const char *v = getenv(key);
    return v ? strdup(v) : NULL;
}

int32_t pion_proc_test_getpid(void) {
    return (int32_t)getpid();
}

int32_t pion_proc_test_note(const char *line) {
    fprintf(stderr, "%s\n", line);
    fflush(stderr);
    return 0;
}

/* A digest of this thread's blocked-signal mask (signals 1..63 as bits). */
int64_t pion_proc_test_sigmask(void) {
    sigset_t cur;
    if (pthread_sigmask(SIG_BLOCK, NULL, &cur) != 0) return -1;
    int64_t bits = 0;
    for (int s = 1; s < 64 && s < NSIG; s++) {
        if (sigismember(&cur, s) == 1) bits |= (int64_t)1 << s;
    }
    return bits;
}

/* Blocks (1) or unblocks (0) `sig` in this thread. */
int32_t pion_proc_test_block(int32_t sig, int32_t block) {
    sigset_t one;
    sigemptyset(&one);
    sigaddset(&one, sig);
    return pthread_sigmask(block ? SIG_BLOCK : SIG_UNBLOCK, &one, NULL) == 0 ? 0 : -1;
}

/* Reaps `pid` behind the handle's back, as a process that ignores SIGCHLD
 * or runs its own waitpid(-1) would: 1 when it was reaped. */
int32_t pion_proc_test_reap_behind(int32_t pid) {
    int st = 0;
    pid_t r;
    do {
        r = waitpid((pid_t)pid, &st, 0);
    } while (r < 0 && errno == EINTR);
    return r == (pid_t)pid ? 1 : 0;
}

int32_t pion_proc_test_is_apple(void) {
#ifdef __APPLE__
    return 1;
#else
    return 0;
#endif
}


/* CPU time this thread has used, in ms (-1 if unknown): a blocking call that
 * waits in poll() uses next to none, a busy loop uses all of its wait. */
int64_t pion_proc_test_thread_cpu_ms(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_THREAD_CPUTIME_ID, &ts) != 0) return -1;
    return (int64_t)ts.tv_sec * 1000 + (int64_t)(ts.tv_nsec / 1000000L);
}
