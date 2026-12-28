/* std/os POSIX (macOS + Linux) glue: process identity, cwd, environment,
 * raw stdin and stdout/stderr bytes, tty detection, signals (termination and
 * general subscription), exit, system information, the local UTC offset,
 * process memory, thread CPU time and opt-in glibc allocator tuning.
 * Linked only into programs that import `os` (`[link.<os>] c_sources`). */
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
#include <limits.h>
#include <poll.h>
#include <pthread.h>
#include <pwd.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <sys/stat.h>
#include <sys/utsname.h>
#include <unistd.h>

#ifdef __APPLE__
#include <TargetConditionals.h>
#include <mach/mach.h>
#include <mach-o/dyld.h>
#include <sys/sysctl.h>
#endif
#ifdef __linux__
#include <sched.h>
#endif
#if defined(__linux__) && defined(__GLIBC__)
#include <malloc.h> /* mallopt, malloc_trim */
#endif
#if !defined(__APPLE__)
#include <stdio_ext.h> /* __fpurge */
#endif

#include "pion_ioerr.h"

/* Every error fills a std/ioerr record (`pion_ioerr.h`): kind, raw code and
 * message. */
static void set_err_k(char *buf, int32_t cap, int32_t kind, int64_t code, const char *msg) {
    pion_ioerr_set(buf, cap, kind, code, msg);
}

static void set_err(char *buf, int32_t cap, const char *msg) {
    set_err_k(buf, cap, PION_IOERR_OTHER, 0, msg);
}

static void set_errno_err(char *buf, int32_t cap, const char *ctx, int err) {
    char *m = pion_ioerr_tag(buf, cap, pion_ioerr_kind_from_errno(err), err);
    if (!m) return;
    snprintf(m, (size_t)(cap - PION_IOERR_HDR), "%s: %s", ctx, strerror(err));
}

/* `s` holds exactly `len` bytes with no embedded NUL. */
static int is_clean_cstr(const char *s, int32_t len) {
    return s && len >= 0 && strlen(s) == (size_t)len;
}

int32_t pion_os_is_windows(void) {
    return 0;
}

int32_t pion_os_getuid(void) {
    return (int32_t)getuid();
}

int32_t pion_os_geteuid(void) {
    return (int32_t)geteuid();
}

int32_t pion_os_getpgrp(void) {
    return (int32_t)getpgrp();
}

int32_t pion_os_pid(void) {
    return (int32_t)getpid();
}

char *pion_os_current_exe(char *err_buf, int32_t err_cap) {
#ifdef __APPLE__
    uint32_t size = 0;
    (void)_NSGetExecutablePath(NULL, &size);
    char *raw = (char *)malloc((size_t)size + 1u);
    if (!raw) {
        set_err_k(err_buf, err_cap, PION_IOERR_OUT_OF_MEMORY, 0, "out of memory");
        return NULL;
    }
    if (_NSGetExecutablePath(raw, &size) != 0) {
        free(raw);
        set_err(err_buf, err_cap, "_NSGetExecutablePath failed");
        return NULL;
    }
    char *out = realpath(raw, NULL);
    int e = errno;
    free(raw);
    if (!out) set_errno_err(err_buf, err_cap, "realpath(executable) failed", e);
    return out;
#else
    /* readlink, not realpath: the link target stays readable after the
     * binary was replaced or deleted (self-update), with " (deleted)". */
    size_t cap = 256;
    for (;;) {
        char *buf = (char *)malloc(cap);
        if (!buf) {
            set_err_k(err_buf, err_cap, PION_IOERR_OUT_OF_MEMORY, 0, "out of memory");
            return NULL;
        }
        ssize_t n = readlink("/proc/self/exe", buf, cap);
        if (n < 0) {
            int e = errno;
            free(buf);
            set_errno_err(err_buf, err_cap, "readlink(/proc/self/exe) failed", e);
            return NULL;
        }
        if ((size_t)n < cap) {
            static const char deleted[] = " (deleted)";
            size_t dl = sizeof(deleted) - 1u;
            if ((size_t)n > dl && memcmp(buf + n - dl, deleted, dl) == 0) n -= (ssize_t)dl;
            buf[n] = '\0';
            return buf;
        }
        free(buf);
        if (cap >= (1u << 20)) {
            set_err(err_buf, err_cap, "readlink(/proc/self/exe): path too long");
            return NULL;
        }
        cap *= 2u;
    }
#endif
}

char *pion_os_cwd(char *err_buf, int32_t err_cap) {
    size_t cap = 256;
    for (;;) {
        char *buf = (char *)malloc(cap);
        if (!buf) {
            set_err_k(err_buf, err_cap, PION_IOERR_OUT_OF_MEMORY, 0, "out of memory");
            return NULL;
        }
        if (getcwd(buf, cap)) return buf;
        int e = errno;
        free(buf);
        if (e != ERANGE || cap >= (1u << 24)) {
            set_errno_err(err_buf, err_cap, "getcwd failed", e);
            return NULL;
        }
        cap *= 2;
    }
}

int32_t pion_os_chdir(const char *path, int32_t len, char *err_buf, int32_t err_cap) {
    if (!is_clean_cstr(path, len) || len == 0) {
        set_err_k(err_buf, err_cap, PION_IOERR_INVALID_INPUT, 0, "chdir: path must be non-empty and NUL-free");
        return -1;
    }
    if (chdir(path) != 0) {
        set_errno_err(err_buf, err_cap, "chdir failed", errno);
        return -1;
    }
    return 0;
}

static int check_env_key(const char *key, int32_t klen, char *err_buf, int32_t err_cap) {
    if (!is_clean_cstr(key, klen) || klen == 0 || strchr(key, '=')) {
        set_err_k(err_buf, err_cap, PION_IOERR_INVALID_INPUT, 0, "environment variable name must be non-empty and contain no '=' or NUL");
        return 0;
    }
    return 1;
}

int32_t pion_os_env_set(const char *key, int32_t klen, const char *val, int32_t vlen,
                        char *err_buf, int32_t err_cap) {
    if (!check_env_key(key, klen, err_buf, err_cap)) return -1;
    if (!is_clean_cstr(val, vlen)) {
        set_err_k(err_buf, err_cap, PION_IOERR_INVALID_INPUT, 0, "environment variable value must not contain NUL");
        return -1;
    }
    if (setenv(key, val, 1) != 0) {
        set_errno_err(err_buf, err_cap, "setenv failed", errno);
        return -1;
    }
    return 0;
}

int32_t pion_os_env_unset(const char *key, int32_t klen, char *err_buf, int32_t err_cap) {
    if (!check_env_key(key, klen, err_buf, err_cap)) return -1;
    if (unsetenv(key) != 0) {
        set_errno_err(err_buf, err_cap, "unsetenv failed", errno);
        return -1;
    }
    return 0;
}

/* The runtime's stdin reader (pion_rt.c), whose buffer `io_read_line` fills. */
extern int64_t pion_world_stdin_read(void *buf, int64_t max, int32_t sticky);

/* Reads stdin until EOF. Returns a malloc'd buffer (never NULL on success, even when empty). */
uint8_t *pion_os_stdin_read_all(int64_t max, int32_t *len_out, char *err_buf, int32_t err_cap) {
    /* More than `max` bytes (`max` + 1 read) is FileTooLarge; `max` <= 1 GiB
     * keeps the length an int32_t. */
    if (max < 0) max = 0;
    if (max > (int64_t)1 << 30) max = (int64_t)1 << 30;
    size_t limit = (size_t)max + 1u;
    size_t cap = limit < 65536u ? limit : 65536u, len = 0;
    char too_large[64];
    snprintf(too_large, sizeof(too_large), "stdin input exceeds %lld bytes", (long long)max);
    uint8_t *buf = (uint8_t *)malloc(cap);
    if (!buf) {
        set_err_k(err_buf, err_cap, PION_IOERR_OUT_OF_MEMORY, 0, "out of memory");
        return NULL;
    }
    for (;;) {
        if (len == cap) {
            size_t ncap = cap * 2u > limit ? limit : cap * 2u;
            uint8_t *nb = (uint8_t *)realloc(buf, ncap);
            if (!nb) {
                free(buf);
                set_err_k(err_buf, err_cap, PION_IOERR_OUT_OF_MEMORY, 0, "out of memory");
                return NULL;
            }
            buf = nb;
            cap = ncap;
        }
        int64_t n = pion_world_stdin_read(buf + len, (int64_t)(cap - len), 1);
        if (n < 0) {
            int e = errno;
            free(buf);
            set_errno_err(err_buf, err_cap, "read stdin failed", e);
            return NULL;
        }
        if (n == 0) break;
        len += (size_t)n;
        if (len > (size_t)max) {
            free(buf);
            set_err_k(err_buf, err_cap, PION_IOERR_FILE_TOO_LARGE, 0, too_large);
            return NULL;
        }
    }
    *len_out = (int32_t)len;
    return buf;
}

int32_t pion_os_isatty(int32_t fd) {
    if (fd < 0 || fd > 2) return 0;
    return isatty(fd) ? 1 : 0;
}

/* ---- Signals ----------------------------------------------------------
 * One handler serves both the termination API (`install_terminate_handler`:
 * SIGINT / SIGTERM / SIGHUP, first one recorded) and the general
 * subscription API (`signal_notify`). It only stores flags in
 * `volatile sig_atomic_t` slots and writes one byte to a non-blocking
 * close-on-exec self-pipe (all async-signal-safe): the termination pipe gets
 * a wake-up byte, the notify pipe an 8-byte packet {signal, generation}
 * (one atomic write below PIPE_BUF), written only when that signal is not
 * already queued, so repeats of one signal merge while different signals
 * queue in arrival order. `signal_reset` bumps the signal's generation:
 * packets of an older generation still in the pipe are dropped by
 * `signal_wait`, so an arrival a reset discarded never comes back. */
#define OS_NSIG 65
static volatile sig_atomic_t g_term_sig = 0;
static volatile sig_atomic_t g_sig_term[OS_NSIG];    /* recorded as termination */
static volatile sig_atomic_t g_sig_notify[OS_NSIG];  /* subscribed via signal_notify */
/* Queued in the notify pipe: 0, or the generation + 1 of the queued packet. */
static int g_sig_pending[OS_NSIG];
static int g_sig_gen[OS_NSIG]; /* bumped by signal_reset (mod 2^30) */
static struct sigaction g_sig_old[OS_NSIG];          /* disposition before we hooked it */
static int g_sig_hooked[OS_NSIG];
static int g_term_pipe[2] = {-1, -1};
static int g_notify_pipe[2] = {-1, -1};
static pthread_mutex_t g_term_mu = PTHREAD_MUTEX_INITIALIZER;
static int g_term_installed = 0;

static void on_signal(int sig) {
    int saved = errno;
    if (sig > 0 && sig < OS_NSIG) {
        if (g_sig_term[sig]) {
            if (g_term_sig == 0) g_term_sig = sig;
            int tfd = __atomic_load_n(&g_term_pipe[1], __ATOMIC_ACQUIRE);
            if (tfd >= 0) {
                char c = 1;
                ssize_t r = write(tfd, &c, 1);
                (void)r;
            }
        }
        int nfd = __atomic_load_n(&g_notify_pipe[1], __ATOMIC_ACQUIRE);
        if (g_sig_notify[sig] && nfd >= 0) {
            int gen = __atomic_load_n(&g_sig_gen[sig], __ATOMIC_ACQUIRE);
            int mark = gen + 1;
            if (__atomic_exchange_n(&g_sig_pending[sig], mark, __ATOMIC_SEQ_CST) != mark) {
                uint32_t pkt[2] = {(uint32_t)sig, (uint32_t)gen};
                ssize_t r = write(nfd, pkt, sizeof(pkt));
                (void)r;
            }
        }
    }
    errno = saved;
}

static int set_fd_flags(int fd) {
    int fdf = fcntl(fd, F_GETFD);
    int fl = fcntl(fd, F_GETFL);
    if (fdf < 0 || fl < 0) return -1;
    if (fcntl(fd, F_SETFD, fdf | FD_CLOEXEC) != 0) return -1;
    return fcntl(fd, F_SETFL, fl | O_NONBLOCK);
}

/* Opens a non-blocking close-on-exec pipe into `out` (caller holds g_term_mu). */
static int open_self_pipe(int out[2], char *err_buf, int32_t err_cap) {
    int fds[2];
    if (pipe(fds) != 0) {
        set_errno_err(err_buf, err_cap, "pipe failed", errno);
        return -1;
    }
    if (set_fd_flags(fds[0]) != 0 || set_fd_flags(fds[1]) != 0) {
        int e = errno;
        close(fds[0]);
        close(fds[1]);
        set_errno_err(err_buf, err_cap, "fcntl(self-pipe) failed", e);
        return -1;
    }
    /* Published with release stores: signal handlers and waiters read the
     * fds without the mutex. */
    __atomic_store_n(&out[1], fds[1], __ATOMIC_RELEASE);
    __atomic_store_n(&out[0], fds[0], __ATOMIC_RELEASE);
    return 0;
}

/* Points `sig` at on_signal, remembering the previous disposition (caller
 * holds g_term_mu). */
static int hook_signal(int sig) {
    if (g_sig_hooked[sig]) return 0;
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = on_signal;
    sigfillset(&sa.sa_mask);
    sa.sa_flags = SA_RESTART;
    if (sigaction(sig, &sa, &g_sig_old[sig]) != 0) return -1;
    g_sig_hooked[sig] = 1;
    return 0;
}

static void unhook_signal(int sig) {
    if (!g_sig_hooked[sig]) return;
    (void)sigaction(sig, &g_sig_old[sig], NULL);
    g_sig_hooked[sig] = 0;
}

int32_t pion_os_install_terminate(char *err_buf, int32_t err_cap) {
    pthread_mutex_lock(&g_term_mu);
    if (g_term_installed) {
        pthread_mutex_unlock(&g_term_mu);
        return 0;
    }
    if (open_self_pipe(g_term_pipe, err_buf, err_cap) != 0) {
        pthread_mutex_unlock(&g_term_mu);
        return -1;
    }
    static const int sigs[3] = {SIGINT, SIGTERM, SIGHUP};
    int newly[3] = {0, 0, 0};
    for (int i = 0; i < 3; i++) {
        int sig = sigs[i];
        /* A signal the process inherited as ignored (`nohup`, background
         * jobs) stays ignored: it cannot terminate us, so nothing to catch.
         * Judged on the disposition before any signal_notify hook. */
        struct sigaction cur;
        int rc = 0;
        if (g_sig_hooked[sig]) {
            cur = g_sig_old[sig];
        } else {
            rc = sigaction(sig, NULL, &cur);
        }
        if (rc == 0 && cur.sa_handler == SIG_IGN) continue;
        g_sig_term[sig] = 1;
        if (rc == 0 && !g_sig_hooked[sig]) {
            rc = hook_signal(sig);
            if (rc == 0) newly[i] = 1;
        }
        if (rc != 0) {
            int e = errno;
            /* Roll back: restore the handlers we replaced, then drop the pipe. */
            for (int j = 0; j <= i; j++) {
                g_sig_term[sigs[j]] = 0;
                if (newly[j]) unhook_signal(sigs[j]);
            }
            int rfd = g_term_pipe[0], wfd = g_term_pipe[1];
            __atomic_store_n(&g_term_pipe[0], -1, __ATOMIC_RELEASE);
            __atomic_store_n(&g_term_pipe[1], -1, __ATOMIC_RELEASE);
            close(rfd);
            close(wfd);
            pthread_mutex_unlock(&g_term_mu);
            set_errno_err(err_buf, err_cap, "sigaction failed", e);
            return -1;
        }
    }
    g_term_installed = 1;
    pthread_mutex_unlock(&g_term_mu);
    return 0;
}

int32_t pion_os_terminated_signal(void) {
    return (int32_t)g_term_sig;
}

static int64_t mono_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000 + (int64_t)(ts.tv_nsec / 1000000);
}

static void sleep_ms_eintr(int32_t ms) {
    struct timespec ts = {ms / 1000, (long)(ms % 1000) * 1000000L};
    while (nanosleep(&ts, &ts) != 0 && errno == EINTR) {}
}

/* The read ends of the termination and the signal_notify self-pipes (-1
 * until install_terminate_handler / signal_notify created them; stable from
 * then on). Not part of the Pion API: std/proc's child_wait_event
 * (std/proc/csrc/proc_*.c) waits on them next to a child, so a change here
 * must keep that use working (pinned by std/os/os_test.pion). */
void pion_os_signal_handles(int64_t out[2]) {
    out[0] = (int64_t)__atomic_load_n(&g_term_pipe[0], __ATOMIC_ACQUIRE);
    out[1] = (int64_t)__atomic_load_n(&g_notify_pipe[0], __ATOMIC_ACQUIRE);
}

/* poll()s `fd` for input until `deadline` (timeout_ms < 0: forever, 0: once).
 * 1 = readable, 0 = timed out. */
static int wait_readable(int fd, int32_t timeout_ms, int64_t deadline) {
    for (;;) {
        int wait_ms = -1;
        if (timeout_ms == 0) {
            wait_ms = 0;
        } else if (timeout_ms > 0) {
            int64_t left = deadline - mono_ms();
            if (left <= 0) return 0;
            wait_ms = left > INT_MAX ? INT_MAX : (int)left;
        }
        struct pollfd pfd;
        pfd.fd = fd;
        pfd.events = POLLIN;
        pfd.revents = 0;
        int r = poll(&pfd, 1, wait_ms);
        if (r > 0) return 1;
        if (r == 0 || errno != EINTR) return 0;
        if (timeout_ms == 0) return 0;
    }
}

int32_t pion_os_wait_terminated(int32_t timeout_ms) {
    if (g_term_sig != 0) return (int32_t)g_term_sig;
    int fd = __atomic_load_n(&g_term_pipe[0], __ATOMIC_ACQUIRE);
    if (fd < 0) {
        /* No handler installed: nothing can ever arrive; honour a finite timeout. */
        if (timeout_ms > 0) sleep_ms_eintr(timeout_ms);
        return 0;
    }
    int64_t deadline = timeout_ms > 0 ? mono_ms() + timeout_ms : 0;
    while (g_term_sig == 0) {
        if (!wait_readable(fd, timeout_ms, deadline)) break;
        char drain[64];
        while (read(fd, drain, sizeof(drain)) > 0) {}
    }
    return (int32_t)g_term_sig;
}

/* Signal numbers the Pion side asks for by name (they differ by platform). */
int32_t pion_os_signum(int32_t which) {
    switch (which) {
    case 0: return SIGUSR1;
    case 1: return SIGUSR2;
    case 2: return SIGWINCH;
    default: return 0;
    }
}

static int notify_supported(int sig) {
    return sig == SIGHUP || sig == SIGINT || sig == SIGTERM || sig == SIGQUIT ||
           sig == SIGUSR1 || sig == SIGUSR2 || sig == SIGWINCH;
}

int32_t pion_os_signal_notify(int32_t sig, char *err_buf, int32_t err_cap) {
    if (sig <= 0 || sig >= OS_NSIG || !notify_supported(sig)) {
        char msg[96];
        snprintf(msg, sizeof(msg), "signal_notify: unsupported signal %d", (int)sig);
        set_err_k(err_buf, err_cap, PION_IOERR_UNSUPPORTED, 0, msg);
        return -1;
    }
    pthread_mutex_lock(&g_term_mu);
    if (g_notify_pipe[0] < 0 && open_self_pipe(g_notify_pipe, err_buf, err_cap) != 0) {
        pthread_mutex_unlock(&g_term_mu);
        return -1;
    }
    g_sig_notify[sig] = 1;
    if (hook_signal(sig) != 0) {
        int e = errno;
        g_sig_notify[sig] = 0;
        pthread_mutex_unlock(&g_term_mu);
        set_errno_err(err_buf, err_cap, "sigaction failed", e);
        return -1;
    }
    pthread_mutex_unlock(&g_term_mu);
    return 0;
}

int32_t pion_os_signal_reset(int32_t sig, char *err_buf, int32_t err_cap) {
    if (sig <= 0 || sig >= OS_NSIG || !notify_supported(sig)) {
        char msg[96];
        snprintf(msg, sizeof(msg), "signal_reset: unsupported signal %d", (int)sig);
        set_err_k(err_buf, err_cap, PION_IOERR_UNSUPPORTED, 0, msg);
        return -1;
    }
    pthread_mutex_lock(&g_term_mu);
    g_sig_notify[sig] = 0;
    /* New generation first: packets already in the pipe become stale. */
    int gen = (__atomic_load_n(&g_sig_gen[sig], __ATOMIC_RELAXED) + 1) & 0x3FFFFFFF;
    __atomic_store_n(&g_sig_gen[sig], gen, __ATOMIC_RELEASE);
    __atomic_store_n(&g_sig_pending[sig], 0, __ATOMIC_SEQ_CST);
    if (!g_sig_term[sig]) unhook_signal(sig);
    pthread_mutex_unlock(&g_term_mu);
    return 0;
}

/* Drops a queued, not yet taken arrival of `sig` from the signal_notify
 * queue (its packet turns stale, as signal_reset does) while the
 * subscription stays. Not part of the Pion API: std/proc's
 * child_wait_event (std/proc/proc.pion) calls it when it reports `sig` as
 * the termination signal, so one arrival is never reported twice. */
void pion_os_signal_take(int32_t sig) {
    if (sig <= 0 || sig >= OS_NSIG) return;
    pthread_mutex_lock(&g_term_mu);
    if (__atomic_load_n(&g_sig_pending[sig], __ATOMIC_SEQ_CST) != 0) {
        int gen = (__atomic_load_n(&g_sig_gen[sig], __ATOMIC_RELAXED) + 1) & 0x3FFFFFFF;
        __atomic_store_n(&g_sig_gen[sig], gen, __ATOMIC_RELEASE);
        __atomic_store_n(&g_sig_pending[sig], 0, __ATOMIC_SEQ_CST);
    }
    pthread_mutex_unlock(&g_term_mu);
}

/* Next subscribed signal in arrival order, or 0 on timeout. */
int32_t pion_os_signal_wait(int32_t timeout_ms) {
    int fd = __atomic_load_n(&g_notify_pipe[0], __ATOMIC_ACQUIRE);
    if (fd < 0) {
        if (timeout_ms > 0) sleep_ms_eintr(timeout_ms);
        return 0;
    }
    int64_t deadline = timeout_ms > 0 ? mono_ms() + timeout_ms : 0;
    for (;;) {
        uint32_t pkt[2];
        ssize_t r = read(fd, pkt, sizeof(pkt));
        if (r == (ssize_t)sizeof(pkt)) {
            int sig = (int)pkt[0];
            int gen = (int)pkt[1];
            if (sig <= 0 || sig >= OS_NSIG) continue;
            /* Queued before a signal_reset: dropped. */
            if (gen != __atomic_load_n(&g_sig_gen[sig], __ATOMIC_ACQUIRE)) continue;
            int mark = gen + 1;
            /* Taken: a later arrival queues a new packet (an arrival racing
             * with this take merges into it). */
            (void)__atomic_compare_exchange_n(&g_sig_pending[sig], &mark, 0, 0, __ATOMIC_SEQ_CST,
                                              __ATOMIC_SEQ_CST);
            if (!g_sig_notify[sig]) continue;
            return (int32_t)sig;
        }
        if (r > 0) continue; /* not produced: every packet is one atomic write */
        if (r < 0 && errno == EINTR) continue;
        if (!wait_readable(fd, timeout_ms, deadline)) return 0;
    }
}

/* ---- Standard streams ----------------------------------------------------
 * Byte writes go straight to fd 1 / 2 after flushing the CRT stream the
 * runtime's io_print* use (under its lock), so the two never reorder. SIGPIPE
 * is blocked in the calling thread for the write and a SIGPIPE the write
 * raised is consumed, so a closed reader is an EPIPE `Err`, not a kill; on
 * Darwin a program with more threads also keeps it from being raised
 * (`nosigpipe`). The process-wide disposition is left untouched. Returns 0,
 * -2 when the reader is gone (EPIPE) or -1 for any other failure. */
static int write_all_fd(int fd, const uint8_t *p, int64_t len) {
    int64_t off = 0;
    while (off < len) {
        int64_t want = len - off;
        if (want > (1 << 30)) want = 1 << 30;
        ssize_t n = write(fd, p + off, (size_t)want);
        if (n > 0) {
            off += n;
            continue;
        }
        if (n < 0 && errno == EINTR) continue;
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            /* An inherited non-blocking fd: wait until it drains. */
            struct pollfd pfd;
            pfd.fd = fd;
            pfd.events = POLLOUT;
            pfd.revents = 0;
            (void)poll(&pfd, 1, -1);
            continue;
        }
        return n < 0 ? errno : EIO;
    }
    return 0;
}

#ifdef F_SETNOSIGPIPE
/* Darwin raises the SIGPIPE of a write on the process, not on the writing thread,
 * so blocked in the writer alone it reaches any other thread and ends the program.
 * F_SETNOSIGPIPE keeps it from being raised. It belongs to the open file, which
 * stdout and stderr can share (`2>&1`), and so can other processes: it is on only
 * while writes of ours run, and the last of them turns off what we turned on. */
static pthread_mutex_t g_nosigpipe_mu = PTHREAD_MUTEX_INITIALIZER;
static int g_nosigpipe_writes;
static int g_nosigpipe_fd[2] = {-1, -1}; /* where we turned it on, per stream */

static void nosigpipe(int fd, int stream, int on) {
    pthread_mutex_lock(&g_nosigpipe_mu);
    if (on) {
        g_nosigpipe_writes++;
        if (fcntl(fd, F_GETNOSIGPIPE) == 0 && fcntl(fd, F_SETNOSIGPIPE, 1) == 0) g_nosigpipe_fd[stream == 2] = fd;
    } else if (--g_nosigpipe_writes == 0) {
        for (int i = 0; i < 2; i++) {
            if (g_nosigpipe_fd[i] >= 0) (void)fcntl(g_nosigpipe_fd[i], F_SETNOSIGPIPE, 0);
            g_nosigpipe_fd[i] = -1;
        }
    }
    pthread_mutex_unlock(&g_nosigpipe_mu);
}
#endif

int32_t pion_os_stream_write(int32_t stream, const uint8_t *data, int64_t len,
                             char *err_buf, int32_t err_cap) {
    FILE *f = stream == 2 ? stderr : stdout;
    int fd = fileno(f);
    const char *what = stream == 2 ? "write stderr failed" : "write stdout failed";
    flockfile(f);
    /* SIGPIPE is blocked before the fflush too: bytes still in the C buffer
     * meet the same closed reader. */
    sigset_t pipe_set, old;
    sigemptyset(&pipe_set);
    sigaddset(&pipe_set, SIGPIPE);
    pthread_sigmask(SIG_BLOCK, &pipe_set, &old);
#ifdef F_SETNOSIGPIPE
    int others = pthread_is_threaded_np(); /* alone, this thread's mask is enough */
    if (others) nosigpipe(fd, stream, 1);
#endif
    int e = 0;
    errno = 0;
    if (fflush(f) != 0) e = errno ? errno : EIO;
    if (e == 0 && len > 0) e = write_all_fd(fd, data, len);
#ifdef F_SETNOSIGPIPE
    if (others) nosigpipe(fd, stream, 0);
#endif
    if (e == EPIPE && !sigismember(&old, SIGPIPE)) {
        sigset_t pend;
        int got = 0;
        if (sigpending(&pend) == 0 && sigismember(&pend, SIGPIPE)) (void)sigwait(&pipe_set, &got);
    }
    pthread_sigmask(SIG_SETMASK, &old, NULL);
    funlockfile(f);
    if (e != 0) {
        set_errno_err(err_buf, err_cap, what, e);
        return e == EPIPE ? -2 : -1;
    }
    return 0;
}

/* Reads 1..max bytes from stdin: what the runtime's buffer holds first, else one
 * read(0). Returns n > 0, 0 at EOF, -1 on error. */
int32_t pion_os_stdin_read(uint8_t *buf, int32_t max, char *err_buf, int32_t err_cap) {
    if (max <= 0) {
        set_err_k(err_buf, err_cap, PION_IOERR_INVALID_INPUT, 0, "stdin_read: max must be > 0");
        return -1;
    }
    int64_t n = pion_world_stdin_read(buf, max, 0);
    if (n < 0) set_errno_err(err_buf, err_cap, "read stdin failed", errno);
    return (int32_t)n;
}

/* Flushes the CRT streams, then ends the process (atexit handlers run). */
void pion_os_exit(int32_t code) {
    fflush(stdout);
    fflush(stderr);
    exit(code);
}

char *pion_os_user_home_dir(char *err_buf, int32_t err_cap) {
    const size_t max_sz = (size_t)1u << 20;
    long init = sysconf(_SC_GETPW_R_SIZE_MAX);
    size_t sz = (init > 0 && (size_t)init <= max_sz) ? (size_t)init : 16384u;
    for (;;) {
        char *buf = (char *)malloc(sz);
        if (!buf) {
            set_err_k(err_buf, err_cap, PION_IOERR_OUT_OF_MEMORY, 0, "out of memory");
            return NULL;
        }
        struct passwd pwd;
        struct passwd *res = NULL;
        errno = 0;
        int rc = getpwuid_r(getuid(), &pwd, buf, sz, &res);
        int err = rc < 0 ? errno : rc;
        if (err == EINTR) {
            free(buf);
            continue;
        }
        if (err == ERANGE) {
            free(buf);
            if (sz >= max_sz) {
                set_err_k(err_buf, err_cap, PION_IOERR_NOT_FOUND, ERANGE,
                          "user_home_dir: passwd entry exceeds buffer limit");
                return NULL;
            }
            sz = (sz > max_sz / 2u) ? max_sz : sz * 2u;
            continue;
        }
        if (rc == 0 && res && res->pw_dir && res->pw_dir[0] != '\0') {
            char *out = strdup(res->pw_dir);
            free(buf);
            if (!out) {
                set_err_k(err_buf, err_cap, PION_IOERR_OUT_OF_MEMORY, 0, "out of memory");
            }
            return out;
        }
        free(buf);
        set_err_k(err_buf, err_cap, PION_IOERR_NOT_FOUND, err > 0 ? err : 0,
                  "user_home_dir: home directory not found");
        return NULL;
    }
}

/* ---- System information --------------------------------------------------- */
int32_t pion_os_name_id(void) {
#if defined(__ANDROID__)
    return 3;
#elif defined(__OHOS__)
    return 5;
#elif defined(__APPLE__)
#if defined(TARGET_OS_IPHONE) && TARGET_OS_IPHONE
    return 2;
#else
    return 1;
#endif
#elif defined(__linux__)
    return 0;
#else
    return 9;
#endif
}

int32_t pion_os_arch_id(void) {
#if defined(__x86_64__)
    return 0;
#elif defined(__aarch64__)
    return 1;
#elif defined(__riscv) && __riscv_xlen == 64
    return 2;
#else
    return 9;
#endif
}

char *pion_os_version(char *err_buf, int32_t err_cap) {
#ifdef __APPLE__
    char ver[64];
    size_t vlen = sizeof(ver);
    if (sysctlbyname("kern.osproductversion", ver, &vlen, NULL, 0) == 0 && vlen > 1) {
        ver[sizeof(ver) - 1] = '\0';
        char *dup = strdup(ver);
        if (!dup) set_err_k(err_buf, err_cap, PION_IOERR_OUT_OF_MEMORY, 0, "out of memory");
        return dup;
    }
#endif
    struct utsname u;
    if (uname(&u) != 0) {
        set_errno_err(err_buf, err_cap, "uname failed", errno);
        return NULL;
    }
    char *out = strdup(u.release);
    if (!out) set_err_k(err_buf, err_cap, PION_IOERR_OUT_OF_MEMORY, 0, "out of memory");
    return out;
}

char *pion_os_hostname(char *err_buf, int32_t err_cap) {
    char name[1025];
    if (gethostname(name, sizeof(name) - 1) != 0) {
        set_errno_err(err_buf, err_cap, "gethostname failed", errno);
        return NULL;
    }
    name[sizeof(name) - 1] = '\0';
    char *out = strdup(name);
    if (!out) set_err_k(err_buf, err_cap, PION_IOERR_OUT_OF_MEMORY, 0, "out of memory");
    return out;
}

int32_t pion_os_cpu_count(void) {
#if defined(__linux__)
    cpu_set_t set;
    CPU_ZERO(&set);
    if (sched_getaffinity(0, sizeof(set), &set) == 0) {
        int n = CPU_COUNT(&set);
        if (n > 0) return n;
    }
#endif
    long n = sysconf(_SC_NPROCESSORS_ONLN);
    return n > 0 ? (int32_t)(n > INT32_MAX ? INT32_MAX : n) : 1;
}

/* Local UTC offset in seconds at Unix time `secs` (DST included). */
int32_t pion_os_utc_offset(int64_t secs, int32_t *off_out, char *err_buf, int32_t err_cap) {
    time_t t = (time_t)secs;
    if ((int64_t)t != secs) {
        set_err_k(err_buf, err_cap, PION_IOERR_INVALID_INPUT, 0, "utc_offset: time out of range");
        return -1;
    }
    struct tm tm;
    tzset();
    errno = 0;
    if (!localtime_r(&t, &tm)) {
        int e = errno ? errno : EOVERFLOW;
        /* The instant is outside what the C library can represent. */
        char *m = pion_ioerr_tag(err_buf, err_cap, e == EOVERFLOW ? PION_IOERR_INVALID_INPUT : pion_ioerr_kind_from_errno(e), e);
        if (m) snprintf(m, (size_t)(err_cap - PION_IOERR_HDR), "localtime_r failed: %s", strerror(e));
        return -1;
    }
    *off_out = (int32_t)tm.tm_gmtoff;
    return 0;
}

/* ---- process memory, thread CPU time, C allocator ---------------------- */

/* macOS / iOS: out[0] resident, out[1] phys_footprint, out[2] resident peak
 * (`task_info(TASK_VM_INFO)`). Linux / Android read `/proc/self/status`
 * through pion_os_proc_self_status instead (parsed in os.pion). */
int32_t pion_os_process_memory(int64_t *out, char *err_buf, int32_t err_cap) {
#ifdef __APPLE__
    task_vm_info_data_t vm;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    kern_return_t kr = task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vm, &count);
    if (kr != KERN_SUCCESS) {
        char *m = pion_ioerr_tag(err_buf, err_cap, PION_IOERR_OTHER, (int64_t)kr);
        if (m) snprintf(m, (size_t)(err_cap - PION_IOERR_HDR), "task_info(TASK_VM_INFO) failed: %s", mach_error_string(kr));
        return -1;
    }
    out[0] = (int64_t)vm.resident_size;
    out[1] = (int64_t)vm.phys_footprint;
    out[2] = count >= TASK_VM_INFO_REV1_COUNT ? (int64_t)vm.resident_size_peak : 0;
    return 0;
#else
    (void)out;
    set_err_k(err_buf, err_cap, PION_IOERR_UNSUPPORTED, 0, "process_memory: use /proc/self/status");
    return -1;
#endif
}

/* Linux / Android: the bytes of `/proc/self/status` in one malloc'd block of
 * *len_out bytes (the caller frees it); NULL with the error otherwise. */
char *pion_os_proc_self_status(int64_t *len_out, char *err_buf, int32_t err_cap) {
#ifdef __linux__
    int fd;
    do {
        fd = open("/proc/self/status", O_RDONLY | O_CLOEXEC);
    } while (fd < 0 && errno == EINTR);
    if (fd < 0) {
        set_errno_err(err_buf, err_cap, "open /proc/self/status", errno);
        return NULL;
    }
    size_t cap = 4096, len = 0;
    char *buf = (char *)malloc(cap);
    while (buf) {
        if (len == cap) {
            char *nb = cap < (size_t)1 << 20 ? (char *)realloc(buf, cap * 2) : NULL;
            if (!nb) break;
            buf = nb;
            cap *= 2;
        }
        ssize_t n = read(fd, buf + len, cap - len);
        if (n < 0 && errno == EINTR) continue;
        if (n < 0) {
            int e = errno;
            close(fd);
            free(buf);
            set_errno_err(err_buf, err_cap, "read /proc/self/status", e);
            return NULL;
        }
        if (n == 0) {
            close(fd);
            *len_out = (int64_t)len;
            return buf;
        }
        len += (size_t)n;
    }
    close(fd);
    free(buf);
    set_err_k(err_buf, err_cap, PION_IOERR_OUT_OF_MEMORY, 0, "read /proc/self/status: out of memory");
    return NULL;
#else
    (void)len_out;
    set_err_k(err_buf, err_cap, PION_IOERR_UNSUPPORTED, 0, "/proc/self/status: Linux / Android only");
    return NULL;
#endif
}

/* CPU time (user + system) of the calling thread in ns. */
int32_t pion_os_thread_cpu_ns(int64_t *out, char *err_buf, int32_t err_cap) {
    struct timespec ts;
    if (clock_gettime(CLOCK_THREAD_CPUTIME_ID, &ts) != 0) {
        set_errno_err(err_buf, err_cap, "clock_gettime(CLOCK_THREAD_CPUTIME_ID)", errno);
        return -1;
    }
    *out = (int64_t)ts.tv_sec * 1000000000LL + (int64_t)ts.tv_nsec;
    return 0;
}

#if defined(__linux__) && defined(__GLIBC__)
/* The person running the program already chose this setting: the
 * `MALLOC_*` variable is set and non-empty, or GLIBC_TUNABLES names it. */
static int malloc_env_chosen(const char *env, const char *tunable) {
    const char *v = getenv(env);
    if (v && v[0]) return 1;
    const char *t = getenv("GLIBC_TUNABLES");
    size_t len = strlen(tunable);
    while (t) {
        if (strncmp(t, tunable, len) == 0 &&
            (t[len] == '=' || t[len] == ':' || t[len] == '\0')) return 1;
        t = strchr(t, ':');
        if (t) ++t;
    }
    return 0;
}

static int tune_one(int32_t value, const char *env, const char *tunable, int param) {
    if (value <= 0 || malloc_env_chosen(env, tunable)) return 0;
    return mallopt(param, (int)value) == 1;
}
#endif

/* Bit 1 arena_max, 2 mmap_threshold, 4 trim_threshold: each `> 0` value
 * applied with `mallopt` unless its environment setting exists. glibc only;
 * never writes the environment. */
int32_t pion_os_tune_c_allocator(int32_t arena_max, int32_t mmap_threshold, int32_t trim_threshold) {
#if defined(__linux__) && defined(__GLIBC__)
    int32_t r = 0;
    if (tune_one(arena_max, "MALLOC_ARENA_MAX", "glibc.malloc.arena_max", M_ARENA_MAX)) r |= 1;
    if (tune_one(mmap_threshold, "MALLOC_MMAP_THRESHOLD_", "glibc.malloc.mmap_threshold", M_MMAP_THRESHOLD)) r |= 2;
    if (tune_one(trim_threshold, "MALLOC_TRIM_THRESHOLD_", "glibc.malloc.trim_threshold", M_TRIM_THRESHOLD)) r |= 4;
    return r;
#else
    (void)arena_max;
    (void)mmap_threshold;
    (void)trim_threshold;
    return 0;
#endif
}

/* glibc `malloc_trim(0)`: 1 when memory went back to the OS. */
int32_t pion_os_trim_c_allocator(void) {
#if defined(__linux__) && defined(__GLIBC__)
    return malloc_trim(0) == 1;
#else
    return 0;
#endif
}

/* Test hook: 1 when built against glibc on Linux. */
int32_t pion_os_test_is_glibc(void) {
#if defined(__linux__) && defined(__GLIBC__)
    return 1;
#else
    return 0;
#endif
}

/* Test hook (not part of the Pion API): deliver `sig` to this process. (A
 * signal to the caller's whole process group lives in the std/os e2e app,
 * csrc/group_posix.c, behind a private-group check.) */
int32_t pion_os_test_signal_self(int32_t sig) {
    return kill(getpid(), sig) == 0 ? 0 : -1;
}

/* Test hook: `len >= 0` makes fd 0 a pipe holding `data` then EOF (saving the
 * real stdin, `len` <= 4096 so the write never blocks); `len < 0` puts the
 * real stdin back. A byte before `data`, taken here, ends the end of input that
 * an earlier reader saw. */
static int g_saved_stdin = -1;

int32_t pion_os_test_stdin_bytes(const uint8_t *data, int32_t len) {
    if (len >= 0) {
        int fds[2];
        uint8_t skip = 0;
        if (len > 4096 || pipe(fds) != 0 || write(fds[1], &skip, 1) != 1) return -1;
        if (g_saved_stdin < 0) g_saved_stdin = dup(0);
        if (g_saved_stdin < 0 || write(fds[1], data, (size_t)len) != (ssize_t)len || dup2(fds[0], 0) < 0) return -1;
        close(fds[0]);
        close(fds[1]);
        if (pion_world_stdin_read(&skip, 1, 0) != 1) return -1;
    } else {
        if (g_saved_stdin < 0 || dup2(g_saved_stdin, 0) < 0) return -1;
        close(g_saved_stdin);
        g_saved_stdin = -1;
    }
    return 0;
}

/* Test hooks for the kinds of chdir / cwd: mkdir with `mode`, rmdir, and
 * whether permission checks apply to this process (not for root). */
int32_t pion_os_test_mkdir(const char *path, int32_t mode) {
    return mkdir(path, (mode_t)mode) == 0 ? 0 : -1;
}

int32_t pion_os_test_chmod(const char *path, int32_t mode) {
    return chmod(path, (mode_t)mode) == 0 ? 0 : -1;
}

int32_t pion_os_test_rmdir(const char *path) {
    return rmdir(path) == 0 ? 0 : -1;
}

/* Test hook: one greppable stderr line (kept in CI logs) for a skipped case. */
int32_t pion_os_test_note(const char *line) {
    fprintf(stderr, "%s\n", line);
    fflush(stderr);
    return 0;
}

int32_t pion_os_test_perms_apply(void) {
    return geteuid() != 0 ? 1 : 0;
}

/* Test hook for the Windows fixed-zone path; POSIX zones come from `TZ`. */
int32_t pion_os_test_utc_offset_fixed(int64_t secs, int32_t bias_minutes, int32_t *off_out,
                                      char *err_buf, int32_t err_cap) {
    (void)secs;
    (void)bias_minutes;
    (void)off_out;
    set_err_k(err_buf, err_cap, PION_IOERR_UNSUPPORTED, 0, "Windows only");
    return -1;
}

/* Test hook: `on != 0` points fd 1 at a pipe whose read end is already
 * closed (saving the real stdout); `on == 0` puts the real stdout back. */
static int g_saved_stdout = -1;

int32_t pion_os_test_stdout_closed_pipe(int32_t on) {
    if (on) {
        int fds[2];
        fflush(stdout);
        if (g_saved_stdout >= 0 || pipe(fds) != 0) return -1;
        g_saved_stdout = dup(1);
        if (g_saved_stdout < 0 || dup2(fds[1], 1) < 0) return -1;
        close(fds[1]);
        close(fds[0]);
        /* on == 2: also leave bytes unflushed in the C stdout buffer. */
        if (on == 2) fputs("buffered-in-crt", stdout);
        return 0;
    }
    /* Drop whatever is still buffered for the closed pipe (with SIGPIPE
     * blocked and consumed) so it never reaches the real stdout. */
    if (g_saved_stdout < 0) return -1;
#ifdef F_SETNOSIGPIPE
    (void)fcntl(1, F_SETNOSIGPIPE, 1); /* a pipe of this test alone: nothing to put back */
#endif
    {
        sigset_t pipe_set, old;
        sigemptyset(&pipe_set);
        sigaddset(&pipe_set, SIGPIPE);
        pthread_sigmask(SIG_BLOCK, &pipe_set, &old);
        (void)fflush(stdout);
#if defined(__APPLE__)
        (void)fpurge(stdout);
#else
        __fpurge(stdout);
#endif
        clearerr(stdout);
        sigset_t pend;
        int got = 0;
        if (sigpending(&pend) == 0 && sigismember(&pend, SIGPIPE)) (void)sigwait(&pipe_set, &got);
        pthread_sigmask(SIG_SETMASK, &old, NULL);
    }
    if (dup2(g_saved_stdout, 1) < 0) return -1;
    close(g_saved_stdout);
    g_saved_stdout = -1;
    return 0;
}

/* Test hook: whether the open file of fd 1 raises no SIGPIPE now (Darwin; 0 elsewhere). */
int32_t pion_os_test_stdout_nosigpipe(void) {
#ifdef F_GETNOSIGPIPE
    return fcntl(1, F_GETNOSIGPIPE);
#else
    return 0;
#endif
}

/* Test hooks (not part of the Pion API): Windows ctrl_once lock probe (-1 here). */
int32_t pion_os_test_ctrl_lock_arm(void) {
    return -1;
}

int32_t pion_os_test_ctrl_lock_wait(int32_t timeout_ms) {
    (void)timeout_ms;
    return -1;
}

int32_t pion_os_test_ctrl_lock_cleanup(void) {
    return -1;
}

/* ---- environ ------------------------------------------------------------ */

#if defined(__APPLE__)
#include <crt_externs.h>
#define OS_ENVIRON (*_NSGetEnviron())
#else
extern char **environ;
#define OS_ENVIRON environ
#endif

/* Every `environ` entry, each followed by NUL, in one malloc'd block of
 * *len_out bytes (the caller frees it); NULL when out of memory. Read as
 * getenv does: concurrent setenv in another thread is the caller's race. */
char *pion_os_environ(int64_t *len_out) {
    char **env = OS_ENVIRON;
    size_t total = 0;
    for (char **e = env; e && *e; e++) total += strlen(*e) + 1;
    char *out = (char *)malloc(total > 0 ? total : 1);
    if (!out) return NULL;
    size_t off = 0;
    for (char **e = env; e && *e && off < total; e++) {
        size_t n = strlen(*e) + 1;
        if (off + n > total) break; /* the environment grew meanwhile */
        memcpy(out + off, *e, n);
        off += n;
    }
    *len_out = (int64_t)off;
    return out;
}
