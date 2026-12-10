/* std/dial POSIX (macOS, iOS, Linux, Android) glue: TCP connect with a
 * deadline over every address `getaddrinfo` returns (IPv4 and IPv6).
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
#include <sys/types.h>
#include <time.h>
#include <unistd.h>

#include "pion_ioerr.h"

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

/* The error reported when every address failed is the first one (Go's
 * rule): `first_err` keeps it, later failures are ignored. */
#define NOTE_ERR(e) \
    do { \
        if (!first_err) first_err = (e); \
    } while (0)

static int64_t net_now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000 + (int64_t)(ts.tv_nsec / 1000000);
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

/* Returns a connected blocking socket (close-on-exec, TCP_NODELAY, and
 * SO_NOSIGPIPE where available), -2 when `timeout_ms` (> 0) elapsed, or -1
 * with a message in `err_buf`. Every address is tried in order under one
 * shared deadline, each address getting an even share of what is left;
 * `timeout_ms <= 0` waits as long as the OS does. */
int32_t pion_dial_tcp_connect(const char *host, int32_t host_len, int32_t port, int32_t timeout_ms,
                             char *err_buf, int32_t err_cap) {
    if (!host || host_len <= 0 || strlen(host) != (size_t)host_len) {
        set_errk(err_buf, err_cap, PION_IOERR_INVALID_INPUT, 0, "connect: empty host or host with NUL");
        return -1;
    }
    if (port < 1 || port > 65535) {
        set_errk(err_buf, err_cap, PION_IOERR_INVALID_INPUT, 0, "connect to %s:%d: invalid port", host, (int)port);
        return -1;
    }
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
    int64_t deadline = timeout_ms > 0 ? net_now_ms() + timeout_ms : 0;
    int first_err = 0;
    int fd = -1;
    int timed_out = 0;
    for (struct addrinfo *ai = res; ai && fd < 0 && !timed_out; ai = ai->ai_next) {
        /* Each address gets an even share of what is left (the last one all
         * of it), so a first address that hangs or is refused slowly (an IPv6
         * `localhost` with nothing listening) cannot use up the deadline
         * before the others are tried. */
        int64_t addr_deadline = 0;
        if (deadline) {
            int64_t now = net_now_ms();
            if (now >= deadline) {
                timed_out = 1;
                break;
            }
            int64_t left = deadline - now;
            int64_t addrs = 0;
            for (struct addrinfo *r = ai; r; r = r->ai_next) addrs++;
            int64_t share = left / addrs;
            addr_deadline = now + share;
        }
        int s = net_socket(ai->ai_family);
        if (s < 0) {
            NOTE_ERR(errno);
            continue;
        }
        if (net_set_nonblock(s, 1) != 0) {
            NOTE_ERR(errno);
            close(s);
            continue;
        }
        int rc;
        do {
            rc = connect(s, ai->ai_addr, ai->ai_addrlen);
        } while (rc != 0 && errno == EINTR);
        if (rc != 0 && errno != EINPROGRESS) {
            NOTE_ERR(errno);
            close(s);
            continue;
        }
        if (rc != 0) {
            int wait_failed = 0;
            int addr_expired = 0;
            for (;;) {
                int wait_ms = -1;
                if (addr_deadline) {
                    int64_t left = addr_deadline - net_now_ms();
                    if (left <= 0) {
                        addr_expired = 1;
                        break;
                    }
                    wait_ms = left > 0x7fffffff ? 0x7fffffff : (int)left;
                }
                struct pollfd pfd;
                pfd.fd = s;
                pfd.events = POLLOUT;
                pfd.revents = 0;
                int pr = poll(&pfd, 1, wait_ms);
                if (pr > 0) break;
                if (pr == 0) {
                    addr_expired = 1;
                    break;
                }
                if (errno != EINTR) {
                    NOTE_ERR(errno);
                    wait_failed = 1;
                    break;
                }
            }
            if (addr_expired) {
                close(s);
                if (net_now_ms() >= deadline) {
                    timed_out = 1;
                    break;
                }
                NOTE_ERR(ETIMEDOUT);
                continue;
            }
            if (wait_failed) {
                /* The connect is still in progress: never hand it out. */
                close(s);
                continue;
            }
            int soerr = 0;
            socklen_t sl = sizeof(soerr);
            if (getsockopt(s, SOL_SOCKET, SO_ERROR, &soerr, &sl) != 0) soerr = errno;
            if (soerr != 0) {
                NOTE_ERR(soerr);
                close(s);
                continue;
            }
            /* Belt and braces: only a socket with a peer counts as connected. */
            struct sockaddr_storage peer;
            socklen_t pl = sizeof(peer);
            if (getpeername(s, (struct sockaddr *)&peer, &pl) != 0) {
                NOTE_ERR(errno == ENOTCONN ? ECONNREFUSED : errno);
                close(s);
                continue;
            }
        }
        if (net_set_nonblock(s, 0) != 0) {
            NOTE_ERR(errno);
            close(s);
            continue;
        }
        int one = 1;
        (void)setsockopt(s, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
#ifdef SO_NOSIGPIPE
        (void)setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#endif
        fd = s;
    }
    freeaddrinfo(res);
    if (fd >= 0) return (int32_t)fd;
    if (timed_out) {
        set_errk(err_buf, err_cap, PION_IOERR_TIMED_OUT, ETIMEDOUT, "connect to %s:%d timed out after %d ms", host,
                 (int)port, (int)timeout_ms);
        return -2;
    }
    if (!first_err) first_err = ECONNREFUSED;
    set_errk(err_buf, err_cap, pion_ioerr_kind_from_errno(first_err), first_err, "connect to %s:%d failed: %s", host,
             (int)port, strerror(first_err));
    return -1;
}
