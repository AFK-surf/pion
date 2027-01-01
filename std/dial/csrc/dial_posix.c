/* std/dial POSIX (macOS, iOS, Linux, Android) glue: connect with a deadline
 * to one AF_UNIX path or to the TCP addresses from `getaddrinfo` (Happy
 * Eyeballs, RFC 8305: IPv6 and IPv4 interleaved, 250 ms fallback, single-
 * threaded over `poll`), plus POSIX AF_UNIX stream `unix_listen`,
 * `unix_accept` and `unix_socketpair`.
 * Linked only into programs that import `dial` (`[link.<os>] c_sources`). */
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#ifdef __APPLE__
#ifndef _DARWIN_C_SOURCE
#define _DARWIN_C_SOURCE
#endif
#endif

#include <errno.h>
#include <stdarg.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <stdlib.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>

#include "pion_ioerr.h"
#include "dial_internal.h"
#include "dial_numeric.h"

int32_t pion_dial_is_windows(void) {
    return 0;
}

/* Fills the std/ioerr error record `rec` (`pion_ioerr.h`): kind, raw code
 * and the formatted message. */
static void set_errk(char *rec, int32_t cap, int32_t kind, int64_t code, const char *fmt, ...) {
    char *buf = pion_ioerr_tag(rec, cap, kind, code);
    if (!buf) return;
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, (size_t)(cap - PION_IOERR_HDR), fmt, ap);
    va_end(ap);
}

/* Monotonic microseconds: a millisecond clock would let a deadline fire up
 * to 1 ms early, since the start time is truncated. */
static int64_t net_now_us(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000000 + (int64_t)(ts.tv_nsec / 1000);
}

static int net_set_nonblock(int fd, int on) {
    int fl = fcntl(fd, F_GETFL, 0);
    if (fl < 0) return -1;
    int next = on ? (fl | O_NONBLOCK) : (fl & ~O_NONBLOCK);
    return next == fl ? 0 : fcntl(fd, F_SETFL, next);
}

static int net_socket(int family) {
    int fd;
#if defined(SOCK_CLOEXEC)
    fd = socket(family, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (fd >= 0 || errno != EINVAL) return fd;
#endif
    fd = socket(family, SOCK_STREAM, 0);
    if (fd >= 0) {
        int fdfl = fcntl(fd, F_GETFD, 0);
        if (fdfl < 0 || fcntl(fd, F_SETFD, fdfl | FD_CLOEXEC) < 0) {
            close(fd);
            return -1;
        }
    }
    return fd;
}

/* Starts a non-blocking connect to `t`: 1 connected at once, 0 in progress,
 * -1 failed (`*err`). `*fd` is the socket for 1 and 0. */
static int start_attempt(const DialTarget *t, int *fd, int *err) {
    int s;
    if (t->blackhole) {
        /* A listening socket never becomes writable: a connect that never
         * completes, the same on every platform. */
        s = net_socket(AF_INET);
        if (s < 0) {
            *err = errno;
            return -1;
        }
        struct sockaddr_in a;
        memset(&a, 0, sizeof(a));
        a.sin_family = AF_INET;
        a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        if (bind(s, (struct sockaddr *)&a, sizeof(a)) != 0 || listen(s, 1) != 0 || net_set_nonblock(s, 1) != 0) {
            *err = errno;
            close(s);
            return -1;
        }
        if (t->begun) t->begun(s);
        *fd = s;
        return 0;
    }
    s = net_socket(t->family);
    if (s < 0) {
        *err = errno;
        return -1;
    }
    if (net_set_nonblock(s, 1) != 0) {
        *err = errno;
        close(s);
        return -1;
    }
    int rc;
    do {
        rc = connect(s, (const struct sockaddr *)t->addr, (socklen_t)t->addr_len);
    } while (rc != 0 && errno == EINTR);
    if (rc == 0) {
        *fd = s;
        return 1;
    }
    if (errno != EINPROGRESS) {
        *err = errno;
        close(s);
        return -1;
    }
    if (t->begun) t->begun(s);
    *fd = s;
    return 0;
}

/* A writable in-progress socket: 1 connected (SO_ERROR clear and a peer),
 * 0 failed with `*err`. */
static int attempt_connected(int s, int *err) {
    int soerr = 0;
    socklen_t sl = sizeof(soerr);
    if (getsockopt(s, SOL_SOCKET, SO_ERROR, &soerr, &sl) != 0) soerr = errno;
    if (soerr != 0) {
        *err = soerr;
        return 0;
    }
    struct sockaddr_storage peer;
    socklen_t pl = sizeof(peer);
    if (getpeername(s, (struct sockaddr *)&peer, &pl) != 0) {
        *err = errno == ENOTCONN ? ECONNREFUSED : errno;
        return 0;
    }
    return 1;
}

/* The winner: blocking again, TCP_NODELAY, SO_NOSIGPIPE where available. */
static int finish_winner(int s, int family, int *err) {
    if (net_set_nonblock(s, 0) != 0) {
        *err = errno;
        return -1;
    }
    int one = 1;
    if (family != AF_UNIX) (void)setsockopt(s, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
#ifdef SO_NOSIGPIPE
    if (setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one)) != 0 && family == AF_UNIX) {
        *err = errno;
        return -1;
    }
#endif
    return 0;
}

void pion_dial_interleave(const DialTarget *in, size_t n, DialTarget *out) {
    size_t o = 0, i6 = 0, i4 = 0;
    while (o < n) {
        /* Next IPv6 target, then the next of any other family, in turn. */
        while (i6 < n && in[i6].family != AF_INET6) i6++;
        if (i6 < n) out[o++] = in[i6++];
        if (o >= n) break;
        while (i4 < n && in[i4].family == AF_INET6) i4++;
        if (i4 < n) out[o++] = in[i4++];
    }
}

int64_t pion_dial_now_us(void) {
    return net_now_us();
}

static int dial_woken(int wake_fd) {
    if (wake_fd < 0) return 0;
    struct pollfd p = {wake_fd, POLLIN, 0};
    int rc;
    do { rc = poll(&p, 1, 0); } while (rc < 0 && errno == EINTR);
    return rc != 0;
}

int64_t pion_dial_connect_targets_cancel(const DialTarget *t, size_t n, int64_t deadline_us, DialResult *r, int wake_fd) {
    r->timed_out = 0;
    r->err = 0;
    r->started = 0;
    int64_t deadline = deadline_us;
    int fds[DIAL_MAX_INFLIGHT];
    size_t idx[DIAL_MAX_INFLIGHT];
    size_t active = 0, next = 0;
    long first_err = 0;
    size_t first_err_idx = (size_t)-1;
    int64_t next_start = 0; /* start the first attempt at once */
    int winner = -1;
    int family = AF_UNSPEC;
#define NOTE_FAIL(i, e)                                  \
    do {                                                 \
        if (first_err_idx == (size_t)-1 || (i) < first_err_idx) { \
            first_err_idx = (i);                         \
            first_err = (e);                             \
        }                                                \
    } while (0)
    for (;;) {
        /* Start attempts: the first at once, then one per fallback delay or
         * as soon as none is in flight (a failure frees the turn). The clock
         * is read again after every start: a run of attempts that fail at once
         * must not outlive the deadline, and one that is under way has its
         * whole delay from then on. So the wait below asks it before the next
         * one may start, however long this thread was held up meanwhile. */
        if (dial_woken(wake_fd)) break;
        int64_t now = net_now_us();
        while (winner < 0 && next < n && active < DIAL_MAX_INFLIGHT && (active == 0 || now >= next_start)) {
            if (dial_woken(wake_fd) || (deadline && now >= deadline)) break;
            int s = -1;
            int e = 0;
            int st = start_attempt(&t[next], &s, &e);
            r->started++;
            now = net_now_us();
            if (st == 1) {
                winner = s;
                family = t[next].family;
            } else if (st == 0) {
                fds[active] = s;
                idx[active] = next;
                active++;
                next_start = now + (int64_t)DIAL_FALLBACK_MS * 1000;
            } else {
                NOTE_FAIL(next, e);
                next_start = now; /* failed at once: the next may start now */
            }
            next++;
        }
        if (winner >= 0) break;
        /* Every target tried and failed: the first one's error, whatever the
         * clock says now. */
        if (active == 0 && next >= n) break;
        int late = deadline && now >= deadline;
        if (active == 0) { /* only the deadline keeps a target from its turn */
            r->timed_out = 1;
            break;
        }
        int wait_ms = -1;
        if (next < n && active < DIAL_MAX_INFLIGHT) wait_ms = dial_wait_ms_ceil(next_start - now);
        if (deadline) {
            int w = dial_wait_ms_ceil(deadline - now);
            if (wait_ms < 0 || w < wait_ms) wait_ms = w;
        }
        struct pollfd pfd[DIAL_MAX_INFLIGHT + 1];
        for (size_t k = 0; k < active; k++) {
            pfd[k].fd = fds[k];
            pfd[k].events = POLLOUT;
            pfd[k].revents = 0;
        }
        pfd[active] = (struct pollfd){wake_fd, POLLIN, 0};
        nfds_t count = (nfds_t)active + (wake_fd >= 0);
        int pr = poll(pfd, count, wait_ms);
        /* A signal, whose handler may have taken its time: ask once more, before
         * the clock is read. */
        while (pr < 0 && errno == EINTR) pr = poll(pfd, count, 0);
        if (pfd[active].revents) break;
        if (pr < 0) {
            /* The wait itself failed: no attempt can be judged. */
            NOTE_FAIL(idx[0], errno);
            for (size_t k = 0; k < active; k++) close(fds[k]);
            active = 0;
            if (next >= n) break;
            continue;
        }
        if (pr == 0) {
            if (!late) continue;
            r->timed_out = 1; /* asked after the deadline, and none has an answer */
            break;
        }
        /* Ready sockets, in try order: the first connected one wins; failed
         * ones are noted and closed. */
        size_t keep = 0;
        for (size_t k = 0; k < active; k++) {
            if (winner < 0 && pfd[k].revents != 0) {
                int e = 0;
                if (attempt_connected(fds[k], &e)) {
                    winner = fds[k];
                    family = t[idx[k]].family;
                    continue;
                }
                NOTE_FAIL(idx[k], e);
                close(fds[k]);
                next_start = now; /* a failure frees the turn */
                continue;
            }
            fds[keep] = fds[k];
            idx[keep] = idx[k];
            keep++;
        }
        active = keep;
        if (winner >= 0) break;
    }
#undef NOTE_FAIL
    /* Every attempt still in flight loses (closing a socket that never
     * connected sends nothing, so no SIGPIPE). */
    for (size_t k = 0; k < active; k++) close(fds[k]);
    if (winner >= 0) {
        int e = 0;
        if (finish_winner(winner, family, &e) != 0) {
            close(winner);
            r->err = e;
            return -1;
        }
        return winner;
    }
    r->err = first_err ? first_err : ECONNREFUSED;
    return -1;
}

int64_t pion_dial_connect_targets(const DialTarget *t, size_t n, int64_t deadline_us, DialResult *r) {
    return pion_dial_connect_targets_cancel(t, n, deadline_us, r, -1);
}

/* One target uses the same nonblocking connect, poll deadline and SO_ERROR
 * check as TCP. A full Unix socket backlog (EAGAIN) fails immediately. */
int32_t pion_dial_unix_connect(const char *path, int32_t path_len, int32_t timeout_ms,
                               char *err_buf, int32_t err_cap) {
    struct sockaddr_un sa = {0};
    if (!path || path_len <= 0 || (size_t)path_len >= sizeof(sa.sun_path) ||
        memchr(path, 0, (size_t)path_len)) {
        set_errk(err_buf, err_cap, PION_IOERR_INVALID_INPUT, 0, "connect: empty, NUL-containing or too long Unix socket path");
        return -1;
    }
    sa.sun_family = AF_UNIX;
#ifdef __APPLE__
    sa.sun_len = sizeof(sa);
#endif
    memcpy(sa.sun_path, path, (size_t)path_len);
    DialTarget target = {&sa, (int)sizeof(sa), AF_UNIX, 0, NULL};
    int64_t deadline = timeout_ms > 0 ? net_now_us() + (int64_t)timeout_ms * 1000 : 0;
    DialResult r;
    int64_t fd = pion_dial_connect_targets(&target, 1, deadline, &r);
    if (fd >= 0) return (int32_t)fd;
    if (r.timed_out) {
        set_errk(err_buf, err_cap, PION_IOERR_TIMED_OUT, ETIMEDOUT, "connect to %s timed out after %d ms",
                 sa.sun_path, (int)timeout_ms);
        return -2;
    }
    int e = (int)r.err;
    set_errk(err_buf, err_cap, pion_ioerr_kind_from_errno(e), e, "connect to %s failed: %s", sa.sun_path, strerror(e));
    return -1;
}

int32_t pion_dial_unix_listen(const char *path, int32_t path_len, int32_t backlog,
                              char *err_buf, int32_t err_cap) {
    struct sockaddr_un sa = {0};
    if (!path || path_len <= 0 || (size_t)path_len >= sizeof(sa.sun_path) ||
        memchr(path, 0, (size_t)path_len)) {
        set_errk(err_buf, err_cap, PION_IOERR_INVALID_INPUT, 0,
                 "listen: empty, NUL-containing or too long Unix socket path");
        return -1;
    }
    sa.sun_family = AF_UNIX;
#ifdef __APPLE__
    sa.sun_len = sizeof(sa);
#endif
    memcpy(sa.sun_path, path, (size_t)path_len);
    int fd = net_socket(AF_UNIX);
    if (fd < 0) {
        int e = errno;
        set_errk(err_buf, err_cap, pion_ioerr_kind_from_errno(e), e,
                 "listen on %s failed: %s", sa.sun_path, strerror(e));
        return -1;
    }
#ifdef SO_NOSIGPIPE
    int one = 1;
    if (setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one)) != 0) {
        int e = errno;
        close(fd);
        set_errk(err_buf, err_cap, pion_ioerr_kind_from_errno(e), e,
                 "listen on %s failed: %s", sa.sun_path, strerror(e));
        return -1;
    }
#endif
    if (bind(fd, (struct sockaddr *)&sa, sizeof(sa)) != 0) {
        int e = errno;
        close(fd);
        int32_t kind = (e == EADDRINUSE) ? PION_IOERR_ALREADY_EXISTS : pion_ioerr_kind_from_errno(e);
        set_errk(err_buf, err_cap, kind, e, "listen on %s failed: %s", sa.sun_path, strerror(e));
        return -1;
    }
    int bl = backlog > 0 ? (int)backlog : 128;
    if (listen(fd, bl) != 0) {
        int e = errno;
        close(fd);
        (void)unlink(sa.sun_path);
        set_errk(err_buf, err_cap, pion_ioerr_kind_from_errno(e), e,
                 "listen on %s failed: %s", sa.sun_path, strerror(e));
        return -1;
    }
    return (int32_t)fd;
}

int32_t pion_dial_unix_accept(int32_t listen_fd, int32_t timeout_ms,
                              char *err_buf, int32_t err_cap) {
    if (listen_fd < 0) {
        set_errk(err_buf, err_cap, PION_IOERR_INVALID_INPUT, 0, "accept: invalid listen_fd");
        return -1;
    }
    int64_t deadline = timeout_ms > 0 ? net_now_us() + (int64_t)timeout_ms * 1000 : 0;
    for (;;) {
        if (deadline) {
            int64_t now = net_now_us();
            if (now >= deadline) {
                set_errk(err_buf, err_cap, PION_IOERR_TIMED_OUT, ETIMEDOUT,
                         "accept timed out after %d ms", (int)timeout_ms);
                return -2;
            }
            struct pollfd pfd;
            pfd.fd = listen_fd;
            pfd.events = POLLIN;
            pfd.revents = 0;
            int pr = poll(&pfd, 1, dial_wait_ms_ceil(deadline - now));
            if (pr < 0) {
                if (errno == EINTR) continue;
                int e = errno;
                set_errk(err_buf, err_cap, pion_ioerr_kind_from_errno(e), e,
                         "accept failed: %s", strerror(e));
                return -1;
            }
            if (pr == 0) continue;
            if (pfd.revents & POLLNVAL) {
                set_errk(err_buf, err_cap, pion_ioerr_kind_from_errno(EBADF), EBADF,
                         "accept failed: %s", strerror(EBADF));
                return -1;
            }
        }
        int fd = -1;
        int set_cloexec = 0;
#if defined(__linux__) && defined(SOCK_CLOEXEC)
        fd = accept4(listen_fd, NULL, NULL, SOCK_CLOEXEC);
        if (fd < 0 && errno == ENOSYS) {
            fd = accept(listen_fd, NULL, NULL);
            set_cloexec = 1;
        }
#else
        fd = accept(listen_fd, NULL, NULL);
        set_cloexec = 1;
#endif
        if (fd >= 0) {
            if (set_cloexec) {
                int fdfl = fcntl(fd, F_GETFD, 0);
                if (fdfl < 0 || fcntl(fd, F_SETFD, fdfl | FD_CLOEXEC) < 0) {
                    int e = errno;
                    close(fd);
                    set_errk(err_buf, err_cap, pion_ioerr_kind_from_errno(e), e,
                             "accept failed: %s", strerror(e));
                    return -1;
                }
            }
            if (net_set_nonblock(fd, 0) != 0) {
                int e = errno;
                close(fd);
                set_errk(err_buf, err_cap, pion_ioerr_kind_from_errno(e), e,
                         "accept failed: %s", strerror(e));
                return -1;
            }
#ifdef SO_NOSIGPIPE
            int one = 1;
            if (setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one)) != 0) {
                int e = errno;
                int cur = 0;
                socklen_t clen = sizeof(cur);
                if (!(e == EINVAL && getsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &cur, &clen) == 0 && cur != 0)) {
                    close(fd);
                    set_errk(err_buf, err_cap, pion_ioerr_kind_from_errno(e), e,
                             "accept failed: %s", strerror(e));
                    return -1;
                }
            }
#endif
            return (int32_t)fd;
        }
        int e = errno;
        if (e == EINTR) continue;
        if (e == ECONNABORTED) continue;
        if (deadline != 0 && (e == EAGAIN || e == EWOULDBLOCK)) continue;
        set_errk(err_buf, err_cap, pion_ioerr_kind_from_errno(e), e,
                 "accept failed: %s", strerror(e));
        return -1;
    }
}

int32_t pion_dial_unix_socketpair(int32_t *out_fds, char *err_buf, int32_t err_cap) {
    if (!out_fds) {
        set_errk(err_buf, err_cap, PION_IOERR_INVALID_INPUT, 0, "socketpair: null output pointer");
        return -1;
    }
    int fds[2] = {-1, -1};
    int rc = -1;
    int set_cloexec = 0;
#if defined(SOCK_CLOEXEC)
    rc = socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, fds);
    if (rc != 0 && errno == EINVAL) {
        rc = socketpair(AF_UNIX, SOCK_STREAM, 0, fds);
        set_cloexec = 1;
    }
#else
    rc = socketpair(AF_UNIX, SOCK_STREAM, 0, fds);
    set_cloexec = 1;
#endif
    if (rc != 0) {
        int e = errno;
        set_errk(err_buf, err_cap, pion_ioerr_kind_from_errno(e), e,
                 "socketpair failed: %s", strerror(e));
        return -1;
    }
    if (set_cloexec) {
        for (int i = 0; i < 2; i++) {
            int fdfl = fcntl(fds[i], F_GETFD, 0);
            if (fdfl < 0 || fcntl(fds[i], F_SETFD, fdfl | FD_CLOEXEC) < 0) {
                int e = errno;
                close(fds[0]);
                close(fds[1]);
                set_errk(err_buf, err_cap, pion_ioerr_kind_from_errno(e), e,
                         "socketpair failed: %s", strerror(e));
                return -1;
            }
        }
    }
#ifdef SO_NOSIGPIPE
    int one = 1;
    for (int i = 0; i < 2; i++) {
        if (setsockopt(fds[i], SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one)) != 0) {
            int e = errno;
            close(fds[0]);
            close(fds[1]);
            set_errk(err_buf, err_cap, pion_ioerr_kind_from_errno(e), e,
                     "socketpair failed: %s", strerror(e));
            return -1;
        }
    }
#endif
    out_fds[0] = (int32_t)fds[0];
    out_fds[1] = (int32_t)fds[1];
    return 0;
}

/* ---- Cross-platform Local IPC (POSIX AF_UNIX) ---------------------------- */

typedef struct {
    int fd;
    dev_t dev;
    ino_t ino;
    char *path;
} PionPosixLocalListener;

int64_t pion_dial_local_listen(const char *endpoint, int32_t endpoint_len,
                               char *err_buf, int32_t err_cap) {
    if (!endpoint || endpoint_len <= 0 || memchr(endpoint, 0, (size_t)endpoint_len)) {
        set_errk(err_buf, err_cap, PION_IOERR_INVALID_INPUT, 0,
                 "local_listen: empty, NUL-containing or too long Unix socket path");
        return -1;
    }
    char *path_copy = (char *)malloc((size_t)endpoint_len + 1);
    if (!path_copy) {
        set_errk(err_buf, err_cap, PION_IOERR_OUT_OF_MEMORY, ENOMEM, "local_listen: out of memory");
        return -1;
    }
    memcpy(path_copy, endpoint, (size_t)endpoint_len);
    path_copy[endpoint_len] = '\0';
    int32_t fd = pion_dial_unix_listen(path_copy, endpoint_len, 128, err_buf, err_cap);
    if (fd < 0) {
        free(path_copy);
        return -1;
    }
    struct stat st;
    if (lstat(path_copy, &st) != 0) {
        int e = errno;
        close(fd);
        (void)unlink(path_copy);
        set_errk(err_buf, err_cap, pion_ioerr_kind_from_errno(e), e,
                 "local_listen: lstat %s failed: %s", path_copy, strerror(e));
        free(path_copy);
        return -1;
    }
    if (net_set_nonblock(fd, 1) != 0) {
        int e = errno;
        close(fd);
        (void)unlink(path_copy);
        free(path_copy);
        set_errk(err_buf, err_cap, pion_ioerr_kind_from_errno(e), e,
                 "local_listen: fcntl O_NONBLOCK failed: %s", strerror(e));
        return -1;
    }
    PionPosixLocalListener *lst = (PionPosixLocalListener *)malloc(sizeof(PionPosixLocalListener));
    if (!lst) {
        close(fd);
        (void)unlink(path_copy);
        free(path_copy);
        set_errk(err_buf, err_cap, PION_IOERR_OUT_OF_MEMORY, ENOMEM, "local_listen: out of memory");
        return -1;
    }
    lst->fd = (int)fd;
    lst->dev = st.st_dev;
    lst->ino = st.st_ino;
    lst->path = path_copy;
    return (int64_t)(uintptr_t)lst;
}

int64_t pion_dial_local_accept(int64_t listener_handle, int32_t timeout_ms,
                               char *err_buf, int32_t err_cap) {
    if (listener_handle == -1 || listener_handle == 0) {
        set_errk(err_buf, err_cap, PION_IOERR_INVALID_INPUT, 0, "local_accept: invalid listener handle");
        return -1;
    }
    PionPosixLocalListener *lst = (PionPosixLocalListener *)(uintptr_t)listener_handle;
    int listen_fd = lst->fd;
    int64_t deadline = timeout_ms > 0 ? net_now_us() + (int64_t)timeout_ms * 1000 : 0;
    for (;;) {
        int wait_ms = -1;
        if (deadline) {
            int64_t now = net_now_us();
            if (now >= deadline) {
                set_errk(err_buf, err_cap, PION_IOERR_TIMED_OUT, ETIMEDOUT,
                         "local_accept timed out after %d ms", (int)timeout_ms);
                return -1;
            }
            wait_ms = dial_wait_ms_ceil(deadline - now);
        }
        struct pollfd pfd;
        pfd.fd = listen_fd;
        pfd.events = POLLIN;
        pfd.revents = 0;
        int pr = poll(&pfd, 1, wait_ms);
        if (pr < 0) {
            if (errno == EINTR) continue;
            int e = errno;
            set_errk(err_buf, err_cap, pion_ioerr_kind_from_errno(e), e,
                     "local_accept failed: %s", strerror(e));
            return -1;
        }
        if (pr == 0) continue;
        if (pfd.revents & POLLNVAL) {
            set_errk(err_buf, err_cap, pion_ioerr_kind_from_errno(EBADF), EBADF,
                     "local_accept failed: %s", strerror(EBADF));
            return -1;
        }
        int fd = -1;
        int set_cloexec = 0;
#if defined(__linux__) && defined(SOCK_CLOEXEC)
        fd = accept4(listen_fd, NULL, NULL, SOCK_CLOEXEC);
        if (fd < 0 && errno == ENOSYS) {
            fd = accept(listen_fd, NULL, NULL);
            set_cloexec = 1;
        }
#else
        fd = accept(listen_fd, NULL, NULL);
        set_cloexec = 1;
#endif
        if (fd >= 0) {
            if (set_cloexec) {
                int fdfl = fcntl(fd, F_GETFD, 0);
                if (fdfl < 0 || fcntl(fd, F_SETFD, fdfl | FD_CLOEXEC) < 0) {
                    int e = errno;
                    close(fd);
                    set_errk(err_buf, err_cap, pion_ioerr_kind_from_errno(e), e,
                             "local_accept failed: %s", strerror(e));
                    return -1;
                }
            }
            if (net_set_nonblock(fd, 0) != 0) {
                int e = errno;
                close(fd);
                set_errk(err_buf, err_cap, pion_ioerr_kind_from_errno(e), e,
                         "local_accept failed: %s", strerror(e));
                return -1;
            }
#ifdef SO_NOSIGPIPE
            int one = 1;
            if (setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one)) != 0) {
                int e = errno;
                int cur = 0;
                socklen_t clen = sizeof(cur);
                if (!(e == EINVAL && getsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &cur, &clen) == 0 && cur != 0)) {
                    close(fd);
                    set_errk(err_buf, err_cap, pion_ioerr_kind_from_errno(e), e,
                             "local_accept failed: %s", strerror(e));
                    return -1;
                }
            }
#endif
            return (int64_t)fd;
        }
        int e = errno;
        if (e == EINTR || e == ECONNABORTED || e == EAGAIN || e == EWOULDBLOCK) continue;
        set_errk(err_buf, err_cap, pion_ioerr_kind_from_errno(e), e,
                 "local_accept failed: %s", strerror(e));
        return -1;
    }
}

int64_t pion_dial_local_connect(const char *endpoint, int32_t endpoint_len, int32_t timeout_ms,
                                char *err_buf, int32_t err_cap) {
    int32_t fd = pion_dial_unix_connect(endpoint, endpoint_len, timeout_ms, err_buf, err_cap);
    return fd >= 0 ? (int64_t)fd : -1;
}

int32_t pion_dial_local_read(int64_t conn_handle, void *buf, int32_t max_bytes, int32_t timeout_ms,
                             char *err_buf, int32_t err_cap) {
    if (conn_handle < 0 || conn_handle > 0x7fffffff) {
        set_errk(err_buf, err_cap, PION_IOERR_INVALID_INPUT, 0, "local_read: invalid connection handle");
        return -1;
    }
    if (!buf || max_bytes <= 0) {
        set_errk(err_buf, err_cap, PION_IOERR_INVALID_INPUT, 0, "local_read: max_bytes must be > 0");
        return -1;
    }
    int fd = (int)conn_handle;
    int64_t deadline = timeout_ms > 0 ? net_now_us() + (int64_t)timeout_ms * 1000 : 0;
    for (;;) {
        if (deadline) {
            int64_t now = net_now_us();
            if (now >= deadline) {
                set_errk(err_buf, err_cap, PION_IOERR_TIMED_OUT, ETIMEDOUT,
                         "local_read timed out after %d ms", (int)timeout_ms);
                return -2;
            }
            struct pollfd pfd;
            pfd.fd = fd;
            pfd.events = POLLIN;
            pfd.revents = 0;
            int pr = poll(&pfd, 1, dial_wait_ms_ceil(deadline - now));
            if (pr < 0) {
                if (errno == EINTR) continue;
                int e = errno;
                set_errk(err_buf, err_cap, pion_ioerr_kind_from_errno(e), e,
                         "local_read failed: %s", strerror(e));
                return -1;
            }
            if (pr == 0) continue;
            if (pfd.revents & POLLNVAL) {
                set_errk(err_buf, err_cap, pion_ioerr_kind_from_errno(EBADF), EBADF,
                         "local_read failed: %s", strerror(EBADF));
                return -1;
            }
        }
        ssize_t n = read(fd, buf, (size_t)max_bytes);
        if (n >= 0) return (int32_t)n;
        int e = errno;
        if (e == EINTR) continue;
        if (deadline != 0 && (e == EAGAIN || e == EWOULDBLOCK)) continue;
        set_errk(err_buf, err_cap, pion_ioerr_kind_from_errno(e), e,
                 "local_read failed: %s", strerror(e));
        return -1;
    }
}

int32_t pion_dial_local_write(int64_t conn_handle, const void *buf, int32_t len,
                              char *err_buf, int32_t err_cap) {
    if (conn_handle < 0 || conn_handle > 0x7fffffff) {
        set_errk(err_buf, err_cap, PION_IOERR_INVALID_INPUT, 0, "local_write: invalid connection handle");
        return -1;
    }
    if (len < 0 || (len > 0 && !buf)) {
        set_errk(err_buf, err_cap, PION_IOERR_INVALID_INPUT, 0, "local_write: invalid buffer or length");
        return -1;
    }
    if (len == 0) return 0;
    int fd = (int)conn_handle;
    int flags = 0;
#ifdef MSG_NOSIGNAL
    flags = MSG_NOSIGNAL;
#endif
    for (;;) {
        ssize_t n = send(fd, buf, (size_t)len, flags);
        if (n >= 0) return (int32_t)n;
        int e = errno;
        if (e == EINTR) continue;
        set_errk(err_buf, err_cap, pion_ioerr_kind_from_errno(e), e,
                 "local_write failed: %s", strerror(e));
        return -1;
    }
}

int32_t pion_dial_local_write_all(int64_t conn_handle, const void *buf, int32_t len,
                                  char *err_buf, int32_t err_cap) {
    if (conn_handle < 0 || conn_handle > 0x7fffffff) {
        set_errk(err_buf, err_cap, PION_IOERR_INVALID_INPUT, 0, "local_write_all: invalid connection handle");
        return -1;
    }
    if (len < 0 || (len > 0 && !buf)) {
        set_errk(err_buf, err_cap, PION_IOERR_INVALID_INPUT, 0, "local_write_all: invalid buffer or length");
        return -1;
    }
    const uint8_t *p = (const uint8_t *)buf;
    int32_t off = 0;
    while (off < len) {
        int32_t n = pion_dial_local_write(conn_handle, p + off, len - off, err_buf, err_cap);
        if (n < 0) return -1;
        if (n == 0) {
            set_errk(err_buf, err_cap, PION_IOERR_BROKEN_PIPE, EPIPE, "local_write_all: write returned 0 bytes");
            return -1;
        }
        off += n;
    }
    return 0;
}

void pion_dial_local_close(int64_t conn_handle) {
    if (conn_handle >= 0 && conn_handle <= 0x7fffffff) {
        close((int)conn_handle);
    }
}

void pion_dial_local_listener_close(int64_t listener_handle) {
    if (listener_handle != -1 && listener_handle != 0) {
        PionPosixLocalListener *lst = (PionPosixLocalListener *)(uintptr_t)listener_handle;
        if (lst->fd >= 0) close(lst->fd);
        if (lst->path) {
            struct stat cur;
            if (lstat(lst->path, &cur) == 0 && S_ISSOCK(cur.st_mode) &&
                cur.st_dev == lst->dev && cur.st_ino == lst->ino) {
                (void)unlink(lst->path);
            }
            free(lst->path);
        }
        free(lst);
    }
}

char *pion_dial_resolve_host(const char *host, int32_t host_len, int32_t *len_out,
                             char *err_buf, int32_t err_cap) {
    if (!host || host_len <= 0 || strlen(host) != (size_t)host_len) {
        set_errk(err_buf, err_cap, PION_IOERR_INVALID_INPUT, 0, "resolve_host: empty host or host with NUL");
        return NULL;
    }
    struct addrinfo hints;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    hints.ai_protocol = IPPROTO_TCP;
    struct addrinfo *res = NULL;
    int gai = getaddrinfo(host, NULL, &hints, &res);
    char *buf = NULL;
    if (gai == 0) gai = dial_numeric_hosts(res, &buf, len_out);
    if (gai != 0) {
        int sys = errno;
        set_errk(err_buf, err_cap, pion_ioerr_kind_from_gai(gai, sys), gai == EAI_SYSTEM ? sys : gai,
                 "resolve_host %s: %s", host, gai == EAI_SYSTEM ? strerror(sys) : gai_strerror(gai));
    }
    if (res) freeaddrinfo(res);
    return buf;
}

/* Returns a connected blocking socket (close-on-exec, TCP_NODELAY, and
 * SO_NOSIGPIPE where available), -2 when `timeout_ms` (> 0) elapsed, or -1
 * with an error record in `err_buf`. The addresses `getaddrinfo` returns are
 * tried Happy Eyeballs style (pion_dial_connect_targets) under one deadline;
 * `timeout_ms <= 0` waits as long as the OS does. */
static int32_t dial_tcp_connect(const char *host, int32_t host_len, int32_t port, int32_t timeout_ms,
                             int32_t wake_fd, char *err_buf, int32_t err_cap) {
    if (!host || host_len <= 0 || strlen(host) != (size_t)host_len) {
        set_errk(err_buf, err_cap, PION_IOERR_INVALID_INPUT, 0, "connect: empty host or host with NUL");
        return -1;
    }
    if (port < 1 || port > 65535) {
        set_errk(err_buf, err_cap, PION_IOERR_INVALID_INPUT, 0, "connect to %s:%d: invalid port", host, (int)port);
        return -1;
    }
    if (dial_woken(wake_fd)) {
        set_errk(err_buf, err_cap, PION_IOERR_INTERRUPTED, 0, "connect cancelled");
        return -1;
    }
    /* The deadline counts from the call: name resolution cannot be
     * interrupted and may overrun it, but the time it takes is spent. */
    int64_t deadline = timeout_ms > 0 ? net_now_us() + (int64_t)timeout_ms * 1000 : 0;
    char port_s[16];
    snprintf(port_s, sizeof(port_s), "%d", (int)port);
    struct addrinfo hints;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    hints.ai_protocol = IPPROTO_TCP;
    struct addrinfo *res = NULL;
    int gai = getaddrinfo(host, port_s, &hints, &res);
    if (gai != 0 || !res) {
        int sys = errno;
        int32_t kind = gai != 0 ? pion_ioerr_kind_from_gai(gai, sys) : PION_IOERR_HOST_NOT_FOUND;
        set_errk(err_buf, err_cap, kind, gai == EAI_SYSTEM ? (int64_t)sys : (int64_t)gai,
                 "connect to %s:%d: cannot resolve host: %s", host, (int)port,
                 gai == EAI_SYSTEM ? strerror(sys) : gai_strerror(gai));
        if (res) freeaddrinfo(res);
        return -1;
    }
    size_t n = 0;
    for (struct addrinfo *ai = res; ai; ai = ai->ai_next) n++;
    DialTarget *in = (DialTarget *)calloc(n * 2, sizeof(DialTarget));
    if (!in) {
        freeaddrinfo(res);
        set_errk(err_buf, err_cap, PION_IOERR_OUT_OF_MEMORY, ENOMEM, "connect to %s:%d: out of memory", host, (int)port);
        return -1;
    }
    size_t k = 0;
    for (struct addrinfo *ai = res; ai; ai = ai->ai_next, k++) {
        in[k].addr = ai->ai_addr;
        in[k].addr_len = (int)ai->ai_addrlen;
        in[k].family = ai->ai_family;
        in[k].blackhole = 0;
    }
    pion_dial_interleave(in, n, in + n);
    DialResult r;
    int64_t fd = pion_dial_connect_targets_cancel(in + n, n, deadline, &r, wake_fd);
    free(in);
    freeaddrinfo(res);
    if (dial_woken(wake_fd)) {
        if (fd >= 0) close((int)fd);
        set_errk(err_buf, err_cap, PION_IOERR_INTERRUPTED, 0, "connect cancelled");
        return -1;
    }
    if (fd >= 0) return (int32_t)fd;
    if (r.timed_out) {
        set_errk(err_buf, err_cap, PION_IOERR_TIMED_OUT, ETIMEDOUT, "connect to %s:%d timed out after %d ms", host,
                 (int)port, (int)timeout_ms);
        return -2;
    }
    set_errk(err_buf, err_cap, pion_ioerr_kind_from_errno((int)r.err), r.err, "connect to %s:%d failed: %s", host,
             (int)port, strerror((int)r.err));
    return -1;
}

int32_t pion_dial_tcp_connect_cancel(const char *host, int32_t host_len, int32_t port, int32_t timeout_ms,
                                    int32_t wake_fd, char *err_buf, int32_t err_cap) {
    return dial_tcp_connect(host, host_len, port, timeout_ms, wake_fd, err_buf, err_cap);
}

int32_t pion_dial_tcp_connect(const char *host, int32_t host_len, int32_t port, int32_t timeout_ms,
                             char *err_buf, int32_t err_cap) {
    return dial_tcp_connect(host, host_len, port, timeout_ms, -1, err_buf, err_cap);
}
