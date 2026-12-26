/* std/term POSIX (macOS, Linux, iOS, Android) glue: terminal size, raw
 * mode, raw key-byte reads and no-echo password reads on top of termios.
 * Linked only into programs that import `term` (`[link.<os>] c_sources`). */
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
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

#include "pion_ioerr.h"

/* Errors fill a std/ioerr record (`pion_ioerr.h`): kind, raw code, message. */
static void set_err(char *buf, int32_t cap, int32_t kind, int64_t code, const char *msg) {
    pion_ioerr_set(buf, cap, kind, code, msg);
}

static void set_errno_err(char *buf, int32_t cap, const char *ctx, int err) {
    char *m = pion_ioerr_tag(buf, cap, pion_ioerr_kind_from_errno(err), err);
    if (!m) return;
    snprintf(m, (size_t)(cap - PION_IOERR_HDR), "%s: %s", ctx, strerror(err));
}

static int valid_fd(int32_t fd) {
    return fd >= 0 && fd <= 2;
}

int32_t pion_term_is_windows(void) {
    return 0;
}

int32_t pion_term_isatty(int32_t fd) {
    return valid_fd(fd) && isatty(fd) ? 1 : 0;
}

/* 1 with *cols / *rows set when `fd` is a terminal reporting a size. */
int32_t pion_term_size(int32_t fd, int32_t *cols, int32_t *rows) {
    if (!valid_fd(fd) || !isatty(fd)) return 0;
    struct winsize ws;
    memset(&ws, 0, sizeof(ws));
    if (ioctl(fd, TIOCGWINSZ, &ws) != 0 || ws.ws_col == 0 || ws.ws_row == 0) return 0;
    *cols = (int32_t)ws.ws_col;
    *rows = (int32_t)ws.ws_row;
    return 1;
}

/* ---- Raw mode -------------------------------------------------------------
 * The original termios is saved per terminal device, not per fd number:
 * fd 0/1/2 usually share one tty, and saving it again through a second fd
 * would record the raw state as "original". make_raw on any fd of an
 * already-raw terminal only records that fd; restore on any of them puts
 * the terminal back and forgets it (idempotent); normal exit restores
 * every terminal still raw (atexit). */
typedef struct {
    int used;
    int fd;          /* an fd it was made raw through, for tcsetattr */
    dev_t rdev;      /* the terminal device */
    unsigned fds;    /* bit i: made raw through fd i */
    struct termios saved;
} RawTerm;

static pthread_mutex_t g_raw_mu = PTHREAD_MUTEX_INITIALIZER;
static RawTerm g_raw[3];
static int g_atexit_done = 0;

static void restore_all_at_exit(void) {
    pthread_mutex_lock(&g_raw_mu);
    for (int i = 0; i < 3; i++) {
        if (g_raw[i].used) {
            (void)tcsetattr(g_raw[i].fd, TCSANOW, &g_raw[i].saved);
            g_raw[i].used = 0;
        }
    }
    pthread_mutex_unlock(&g_raw_mu);
}

/* The slot of `fd`'s terminal, or -1. *rdev receives its device id. */
static int raw_slot(int fd, dev_t *rdev) {
    struct stat st;
    if (fstat(fd, &st) != 0) return -2;
    *rdev = st.st_rdev;
    for (int i = 0; i < 3; i++) {
        if (g_raw[i].used && g_raw[i].rdev == st.st_rdev) return i;
    }
    return -1;
}

int32_t pion_term_make_raw(int32_t fd, char *err_buf, int32_t err_cap) {
    if (!valid_fd(fd)) {
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, 0, "make_raw: fd must be 0, 1 or 2");
        return -1;
    }
    /* Not a terminal: Unsupported whatever tcgetattr would say (ENOTTY, or
     * ENODEV for /dev/null on macOS). */
    if (!isatty(fd)) {
        set_err(err_buf, err_cap, PION_IOERR_UNSUPPORTED, ENOTTY, "make_raw: not a terminal");
        return -1;
    }
    pthread_mutex_lock(&g_raw_mu);
    struct termios t;
    if (tcgetattr(fd, &t) != 0) {
        int e = errno;
        pthread_mutex_unlock(&g_raw_mu);
        set_errno_err(err_buf, err_cap, "make_raw: tcgetattr failed (not a terminal?)", e);
        return -1;
    }
    dev_t rdev = 0;
    int slot = raw_slot(fd, &rdev);
    if (slot >= 0) {
        g_raw[slot].fds |= 1u << fd; /* same terminal, already raw */
        pthread_mutex_unlock(&g_raw_mu);
        return 0;
    }
    if (slot == -2) {
        int e = errno;
        pthread_mutex_unlock(&g_raw_mu);
        set_errno_err(err_buf, err_cap, "make_raw: fstat failed", e);
        return -1;
    }
    struct termios raw = t;
    /* golang.org/x/term MakeRaw / cfmakeraw. */
    raw.c_iflag &= ~(tcflag_t)(IGNBRK | BRKINT | PARMRK | ISTRIP | INLCR | IGNCR | ICRNL | IXON);
    raw.c_oflag &= ~(tcflag_t)OPOST;
    raw.c_lflag &= ~(tcflag_t)(ECHO | ECHONL | ICANON | ISIG | IEXTEN);
    raw.c_cflag &= ~(tcflag_t)(CSIZE | PARENB);
    raw.c_cflag |= CS8;
    raw.c_cc[VMIN] = 1;
    raw.c_cc[VTIME] = 0;
    if (tcsetattr(fd, TCSANOW, &raw) != 0) {
        int e = errno;
        pthread_mutex_unlock(&g_raw_mu);
        set_errno_err(err_buf, err_cap, "make_raw: tcsetattr failed", e);
        return -1;
    }
    for (int i = 0; i < 3; i++) {
        if (!g_raw[i].used) {
            g_raw[i].used = 1;
            g_raw[i].fd = fd;
            g_raw[i].rdev = rdev;
            g_raw[i].fds = 1u << fd;
            g_raw[i].saved = t;
            break;
        }
    }
    if (!g_atexit_done) {
        g_atexit_done = 1;
        (void)atexit(restore_all_at_exit);
    }
    pthread_mutex_unlock(&g_raw_mu);
    return 0;
}

int32_t pion_term_restore(int32_t fd, char *err_buf, int32_t err_cap) {
    if (!valid_fd(fd)) {
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, 0, "restore: fd must be 0, 1 or 2");
        return -1;
    }
    pthread_mutex_lock(&g_raw_mu);
    int rc = 0;
    int slot = -1;
    for (int i = 0; i < 3; i++) {
        if (g_raw[i].used && (g_raw[i].fds & (1u << fd))) slot = i;
    }
    if (slot >= 0) {
        if (tcsetattr(g_raw[slot].fd, TCSANOW, &g_raw[slot].saved) != 0) {
            set_errno_err(err_buf, err_cap, "restore: tcsetattr failed", errno);
            rc = -1;
        } else {
            g_raw[slot].used = 0;
        }
    }
    pthread_mutex_unlock(&g_raw_mu);
    return rc;
}

static int64_t mono_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000 + (int64_t)(ts.tv_nsec / 1000000);
}

/* Reads up to max_bytes raw bytes from stdin (fd 0, unbuffered). Returns
 * n > 0, 0 = EOF, -1 = timeout, -2 = error. timeout_ms < 0 blocks. */
int32_t pion_term_read(uint8_t *buf, int32_t max_bytes, int32_t timeout_ms,
                       char *err_buf, int32_t err_cap) {
    if (!buf || max_bytes <= 0) {
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, 0, "max_bytes must be > 0");
        return -2;
    }
    int64_t deadline = timeout_ms > 0 ? mono_ms() + timeout_ms : 0;
    for (;;) {
        int wait_ms = -1;
        if (timeout_ms == 0) {
            wait_ms = 0;
        } else if (timeout_ms > 0) {
            int64_t left = deadline - mono_ms();
            if (left <= 0) return -1;
            wait_ms = left > INT_MAX ? INT_MAX : (int)left;
        }
        struct pollfd pfd;
        pfd.fd = 0;
        pfd.events = POLLIN;
        pfd.revents = 0;
        int pr = poll(&pfd, 1, wait_ms);
        if (pr < 0) {
            if (errno == EINTR) continue;
            set_errno_err(err_buf, err_cap, "poll(stdin) failed", errno);
            return -2;
        }
        if (pr == 0) return -1;
        if (pfd.revents & POLLNVAL) {
            set_err(err_buf, err_cap, PION_IOERR_OTHER, EBADF, "stdin is closed");
            return -2;
        }
        ssize_t n = read(0, buf, (size_t)max_bytes);
        if (n < 0) {
            if (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) {
                if (timeout_ms == 0) return -1;
                continue;
            }
            if (errno == EIO) return 0; /* terminal hung up */
            set_errno_err(err_buf, err_cap, "read(stdin) failed", errno);
            return -2;
        }
        return (int32_t)n;
    }
}

/* ---- Password ---------------------------------------------------------------
 * Echo off (ICANON, ISIG and ICRNL on, like golang.org/x/term ReadPassword)
 * for one line from stdin; the prompt goes to stderr once echo is off. SIGINT / SIGTERM / SIGHUP / SIGQUIT during the
 * read put the saved termios back from the handler (tcsetattr is
 * async-signal-safe) and wake the read through a self-pipe; the read then
 * stops, the previous handlers come back and the signal is raised again
 * so it takes its normal course (default: the process ends with echo on;
 * a std/os termination handler: it records the signal). */
static struct termios g_pw_saved;
static volatile sig_atomic_t g_pw_sig = 0;
static int g_pw_pipe[2] = {-1, -1};
static pthread_mutex_t g_pw_mu = PTHREAD_MUTEX_INITIALIZER;

static void on_pw_signal(int sig) {
    int saved = errno;
    (void)tcsetattr(0, TCSANOW, &g_pw_saved);
    if (g_pw_sig == 0) g_pw_sig = sig;
    if (g_pw_pipe[1] >= 0) {
        char c = 1;
        ssize_t r = write(g_pw_pipe[1], &c, 1);
        (void)r;
    }
    errno = saved;
}

static int make_pw_pipe(void) {
    if (pipe(g_pw_pipe) != 0) return -1;
    for (int i = 0; i < 2; i++) {
        int fdf = fcntl(g_pw_pipe[i], F_GETFD);
        int fl = fcntl(g_pw_pipe[i], F_GETFL);
        if (fdf < 0 || fl < 0 || fcntl(g_pw_pipe[i], F_SETFD, fdf | FD_CLOEXEC) != 0 ||
            fcntl(g_pw_pipe[i], F_SETFL, fl | O_NONBLOCK) != 0) {
            close(g_pw_pipe[0]);
            close(g_pw_pipe[1]);
            g_pw_pipe[0] = g_pw_pipe[1] = -1;
            return -1;
        }
    }
    return 0;
}

/* Test hook: deliver `sig` (SIGINT or SIGTERM) once, in the window between
 * the reader's signal check and its poll (it must still end the read). */
static volatile sig_atomic_t g_pw_test_sig_in_window = 0;

int32_t pion_term_test_ctrl_in_password_read(int32_t sig) {
    if (sig != SIGINT && sig != SIGTERM) return -1;
    g_pw_test_sig_in_window = sig;
    return 0;
}

char *pion_term_read_password(const char *prompt, char *err_buf, int32_t err_cap) {
    if (!isatty(0)) {
        set_err(err_buf, err_cap, PION_IOERR_UNSUPPORTED, ENOTTY, "read_password: stdin is not a terminal");
        return NULL;
    }
    pthread_mutex_lock(&g_pw_mu);
    struct termios t;
    if (tcgetattr(0, &t) != 0) {
        int e = errno;
        pthread_mutex_unlock(&g_pw_mu);
        set_errno_err(err_buf, err_cap, "read_password: tcgetattr failed", e);
        return NULL;
    }
    if (make_pw_pipe() != 0) {
        int e = errno;
        pthread_mutex_unlock(&g_pw_mu);
        set_errno_err(err_buf, err_cap, "read_password: pipe failed", e);
        return NULL;
    }
    g_pw_saved = t;
    g_pw_sig = 0;

    static const int sigs[4] = {SIGINT, SIGTERM, SIGHUP, SIGQUIT};
    struct sigaction old[4];
    int replaced[4] = {0, 0, 0, 0};
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = on_pw_signal;
    sigfillset(&sa.sa_mask);
    sa.sa_flags = 0; /* no SA_RESTART: the poll below sees EINTR */
    for (int i = 0; i < 4; i++) {
        /* A signal inherited as ignored stays ignored. */
        if (sigaction(sigs[i], NULL, &old[i]) == 0 && old[i].sa_handler != SIG_IGN) {
            replaced[i] = sigaction(sigs[i], &sa, NULL) == 0;
        }
    }

    struct termios quiet = t;
    quiet.c_lflag &= ~(tcflag_t)ECHO;
    quiet.c_lflag |= ICANON | ISIG;
    quiet.c_iflag |= ICRNL;
    int err = 0;
    const char *what = NULL;
    int32_t what_kind = PION_IOERR_OTHER; /* the kind of `what` when `err` is 0 */
    size_t cap = 128, len = 0;
    char *out = (char *)malloc(cap);
    int done = 0, eof = 0;
    if (!out) {
        what = "read_password: out of memory";
        what_kind = PION_IOERR_OUT_OF_MEMORY;
    } else if (g_pw_sig != 0) {
        /* A signal arrived before echo went off: no prompt, no read. */
    } else if (tcsetattr(0, TCSANOW, &quiet) != 0) {
        err = errno;
        what = "read_password: tcsetattr failed";
    } else if (prompt && prompt[0] != '\0' && g_pw_sig == 0) {
        /* Only now that echo is off: keys typed after seeing the prompt
         * can no longer be echoed. */
        size_t left = strlen(prompt);
        const char *pp = prompt;
        while (left > 0) {
            ssize_t w = write(2, pp, left);
            if (w < 0 && errno == EINTR) continue;
            if (w <= 0) break;
            pp += w;
            left -= (size_t)w;
        }
    }
    while (!what && !done && g_pw_sig == 0) {
        struct pollfd pfd[2];
        pfd[0].fd = 0;
        pfd[0].events = POLLIN;
        pfd[0].revents = 0;
        pfd[1].fd = g_pw_pipe[0];
        pfd[1].events = POLLIN;
        pfd[1].revents = 0;
        if (g_pw_test_sig_in_window != 0) {
            int ts = (int)g_pw_test_sig_in_window;
            g_pw_test_sig_in_window = 0;
            /* Only a signal this read catches (one inherited as ignored stays
             * ignored and would not end it). */
            if (replaced[ts == SIGINT ? 0 : 1]) (void)raise(ts);
        }
        int pr = poll(pfd, 2, -1);
        if (pr < 0) {
            if (errno == EINTR) continue;
            err = errno;
            what = "read_password: poll failed";
            break;
        }
        if (g_pw_sig != 0 || (pfd[1].revents & POLLIN)) break;
        char c;
        ssize_t n = read(0, &c, 1);
        if (n < 0) {
            if (errno == EINTR || errno == EAGAIN) continue;
            if (errno == EIO) {
                eof = 1;
                break;
            }
            err = errno;
            what = "read_password: read failed";
            break;
        }
        if (n == 0) {
            eof = 1;
            break;
        }
        if (c == '\n') {
            done = 1;
            break;
        }
        if (len + 2 > cap) {
            if (cap >= (1u << 16)) {
                what = "read_password: line longer than 64 KiB";
                what_kind = PION_IOERR_INVALID_DATA;
                break;
            }
            char *nb = (char *)realloc(out, cap * 2u);
            if (!nb) {
                what = "read_password: out of memory";
                what_kind = PION_IOERR_OUT_OF_MEMORY;
                break;
            }
            out = nb;
            cap *= 2u;
        }
        out[len++] = c;
    }
    /* Interrupted or failed mid-line (too long, out of memory, read
     * error): TCSAFLUSH also discards what is left of the line, so no part
     * of a password reaches the next reader of the terminal. */
    (void)tcsetattr(0, (g_pw_sig != 0 || (what && !done)) ? TCSAFLUSH : TCSANOW, &t);
    for (int i = 0; i < 4; i++) {
        if (replaced[i]) (void)sigaction(sigs[i], &old[i], NULL);
    }
    int sig = (int)g_pw_sig;
    close(g_pw_pipe[0]);
    close(g_pw_pipe[1]);
    g_pw_pipe[0] = g_pw_pipe[1] = -1;
    pthread_mutex_unlock(&g_pw_mu);

    if (sig != 0) {
        free(out);
        char *m = pion_ioerr_tag(err_buf, err_cap, PION_IOERR_INTERRUPTED, EINTR);
        if (m) snprintf(m, (size_t)(err_cap - PION_IOERR_HDR), "read_password: interrupted by signal %d", sig);
        (void)raise(sig);
        return NULL;
    }
    if (what) {
        free(out);
        if (err) set_errno_err(err_buf, err_cap, what, err);
        else set_err(err_buf, err_cap, what_kind, 0, what);
        return NULL;
    }
    if (eof && len == 0) {
        free(out);
        set_err(err_buf, err_cap, PION_IOERR_UNEXPECTED_EOF, 0, "read_password: EOF");
        return NULL;
    }
    if (len > 0 && out[len - 1] == '\r') len--;
    out[len] = '\0';
    return out;
}

/* POSIX terminals interpret VT sequences natively: VT output is "on"
 * exactly when output stream `fd` (1 or 2) is a terminal. */
int32_t pion_term_enable_vt(int32_t fd) {
    return (fd == 1 || fd == 2) ? pion_term_isatty(fd) : 0;
}

