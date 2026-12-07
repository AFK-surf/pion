/* std/os POSIX (macOS + Linux) glue: process identity, cwd, environment,
 * raw stdin, tty detection and async-signal-safe termination notification.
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
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#ifdef __APPLE__
#include <mach-o/dyld.h>
#endif

static void set_err(char *buf, int32_t cap, const char *msg) {
    if (!buf || cap <= 0) return;
    snprintf(buf, (size_t)cap, "%s", msg ? msg : "unknown error");
}

static void set_errno_err(char *buf, int32_t cap, const char *ctx, int err) {
    if (!buf || cap <= 0) return;
    snprintf(buf, (size_t)cap, "%s: %s", ctx, strerror(err));
}

/* `s` holds exactly `len` bytes with no embedded NUL. */
static int is_clean_cstr(const char *s, int32_t len) {
    return s && len >= 0 && strlen(s) == (size_t)len;
}

int32_t pion_os_is_windows(void) {
    return 0;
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
        set_err(err_buf, err_cap, "out of memory");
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
            set_err(err_buf, err_cap, "out of memory");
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
            set_err(err_buf, err_cap, "out of memory");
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
        set_err(err_buf, err_cap, "chdir: path must be non-empty and NUL-free");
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
        set_err(err_buf, err_cap, "environment variable name must be non-empty and contain no '=' or NUL");
        return 0;
    }
    return 1;
}

int32_t pion_os_env_set(const char *key, int32_t klen, const char *val, int32_t vlen,
                        char *err_buf, int32_t err_cap) {
    if (!check_env_key(key, klen, err_buf, err_cap)) return -1;
    if (!is_clean_cstr(val, vlen)) {
        set_err(err_buf, err_cap, "environment variable value must not contain NUL");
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

/* Reads stdin (through the same `FILE *stdin` buffer `read_line` uses) until
 * EOF. Returns a malloc'd buffer (never NULL on success, even when empty). */
uint8_t *pion_os_stdin_read_all(int32_t *len_out, char *err_buf, int32_t err_cap) {
    size_t cap = 65536, len = 0;
    uint8_t *buf = (uint8_t *)malloc(cap);
    if (!buf) {
        set_err(err_buf, err_cap, "out of memory");
        return NULL;
    }
    for (;;) {
        if (len == cap) {
            if (cap >= (size_t)INT32_MAX / 2u) {
                free(buf);
                set_err(err_buf, err_cap, "stdin input exceeds 1 GiB");
                return NULL;
            }
            uint8_t *nb = (uint8_t *)realloc(buf, cap * 2u);
            if (!nb) {
                free(buf);
                set_err(err_buf, err_cap, "out of memory");
                return NULL;
            }
            buf = nb;
            cap *= 2u;
        }
        size_t n = fread(buf + len, 1, cap - len, stdin);
        len += n;
        if (n == 0) {
            if (ferror(stdin)) {
                int e = errno;
                clearerr(stdin);
                if (e == EINTR) continue;
                free(buf);
                set_errno_err(err_buf, err_cap, "read stdin failed", e);
                return NULL;
            }
            break;
        }
    }
    *len_out = (int32_t)len;
    return buf;
}

int32_t pion_os_isatty(int32_t fd) {
    if (fd < 0 || fd > 2) return 0;
    return isatty(fd) ? 1 : 0;
}

/* ---- Termination signals: SIGINT / SIGTERM / SIGHUP --------------------
 * The handler only stores the first signal number in a sig_atomic_t and
 * writes one byte to a non-blocking close-on-exec self-pipe (both
 * async-signal-safe); `pion_os_wait_terminated` poll()s the read end. */
static volatile sig_atomic_t g_term_sig = 0;
static int g_term_pipe[2] = {-1, -1};
static pthread_mutex_t g_term_mu = PTHREAD_MUTEX_INITIALIZER;
static int g_term_installed = 0;

static void on_term_signal(int sig) {
    int saved = errno;
    if (g_term_sig == 0) g_term_sig = sig;
    if (g_term_pipe[1] >= 0) {
        char c = 1;
        ssize_t r = write(g_term_pipe[1], &c, 1);
        (void)r;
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

int32_t pion_os_install_terminate(char *err_buf, int32_t err_cap) {
    pthread_mutex_lock(&g_term_mu);
    if (g_term_installed) {
        pthread_mutex_unlock(&g_term_mu);
        return 0;
    }
    int fds[2];
    if (pipe(fds) != 0) {
        int e = errno;
        pthread_mutex_unlock(&g_term_mu);
        set_errno_err(err_buf, err_cap, "pipe failed", e);
        return -1;
    }
    if (set_fd_flags(fds[0]) != 0 || set_fd_flags(fds[1]) != 0) {
        int e = errno;
        close(fds[0]);
        close(fds[1]);
        pthread_mutex_unlock(&g_term_mu);
        set_errno_err(err_buf, err_cap, "fcntl(self-pipe) failed", e);
        return -1;
    }
    g_term_pipe[0] = fds[0];
    g_term_pipe[1] = fds[1];
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = on_term_signal;
    sigfillset(&sa.sa_mask);
    sa.sa_flags = SA_RESTART;
    static const int sigs[3] = {SIGINT, SIGTERM, SIGHUP};
    struct sigaction old[3];
    int set[3] = {0, 0, 0};
    for (int i = 0; i < 3; i++) {
        /* A signal the process inherited as ignored (`nohup`, background
         * jobs) stays ignored: it cannot terminate us, so nothing to catch. */
        int rc = sigaction(sigs[i], NULL, &old[i]);
        if (rc == 0 && old[i].sa_handler == SIG_IGN) continue;
        if (rc == 0) rc = sigaction(sigs[i], &sa, NULL);
        if (rc == 0) {
            set[i] = 1;
        } else {
            int e = errno;
            /* Roll back: restore the handlers we replaced, then drop the pipe. */
            while (i-- > 0) {
                if (set[i]) (void)sigaction(sigs[i], &old[i], NULL);
            }
            g_term_pipe[0] = -1;
            g_term_pipe[1] = -1;
            close(fds[0]);
            close(fds[1]);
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

int32_t pion_os_wait_terminated(int32_t timeout_ms) {
    if (g_term_sig != 0) return (int32_t)g_term_sig;
    int fd = g_term_pipe[0];
    if (fd < 0) {
        /* No handler installed: nothing can ever arrive; honour a finite timeout. */
        if (timeout_ms > 0) {
            struct timespec ts = {timeout_ms / 1000, (long)(timeout_ms % 1000) * 1000000L};
            while (nanosleep(&ts, &ts) != 0 && errno == EINTR) {}
        }
        return 0;
    }
    int64_t deadline = timeout_ms > 0 ? mono_ms() + timeout_ms : 0;
    while (g_term_sig == 0) {
        int wait_ms = -1;
        if (timeout_ms == 0) {
            wait_ms = 0;
        } else if (timeout_ms > 0) {
            int64_t left = deadline - mono_ms();
            if (left <= 0) break;
            wait_ms = left > INT_MAX ? INT_MAX : (int)left;
        }
        struct pollfd pfd;
        pfd.fd = fd;
        pfd.events = POLLIN;
        pfd.revents = 0;
        int r = poll(&pfd, 1, wait_ms);
        if (r > 0) {
            char drain[64];
            while (read(fd, drain, sizeof(drain)) > 0) {}
            continue;
        }
        if (r == 0 || errno != EINTR) break;
    }
    return (int32_t)g_term_sig;
}

/* Test hooks (not part of the Pion API). `_self`: deliver `sig` to this
 * process. `_group`: to the caller's whole process group, the way a
 * terminal's Ctrl+C reaches a foreground job (only for a process that
 * `std/proc` put in its own group). */
int32_t pion_os_test_signal_self(int32_t sig) {
    return kill(getpid(), sig) == 0 ? 0 : -1;
}

int32_t pion_os_test_signal_group(int32_t sig) {
    return kill(0, sig) == 0 ? 0 : -1;
}
