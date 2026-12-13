/* std/dial Windows glue (MSVC, MinGW-w64 and arm64 Windows; kernel32 +
 * ws2_32 + CRT only): TCP connect with a deadline over every address
 * `GetAddrInfoW` returns (IPv4 and IPv6), Happy Eyeballs style (RFC 8305):
 * IPv6 and IPv4 interleaved, the next attempt started 250 ms after the
 * previous or as soon as one fails, the first to connect wins; single-threaded
 * over `select` (which reports a refused connect in `exceptfds` on every
 * Windows version). Windows retries a refused connect for about 2 s, so a
 * refused `::1` no longer holds up `127.0.0.1`. Linked only into programs that
 * import `dial` (`[link.windows] c_sources`). */
#ifdef _WIN32

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>

#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "pion_ioerr.h"
#include "dial_internal.h"

static int64_t now_us(void);

int32_t pion_dial_is_windows(void) {
    return 1;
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

int32_t pion_dial_unix_connect(const char *path, int32_t path_len, int32_t timeout_ms,
                               char *err_buf, int32_t err_cap) {
    (void)path;
    (void)path_len;
    (void)timeout_ms;
    set_errk(err_buf, err_cap, PION_IOERR_UNSUPPORTED, 0, "connect: std/dial does not support AF_UNIX on Windows");
    return -1;
}

int32_t pion_dial_unix_listen(const char *path, int32_t path_len, int32_t backlog,
                              char *err_buf, int32_t err_cap) {
    (void)path;
    (void)path_len;
    (void)backlog;
    set_errk(err_buf, err_cap, PION_IOERR_UNSUPPORTED, 0, "listen: std/dial does not support AF_UNIX on Windows");
    return -1;
}

int32_t pion_dial_unix_accept(int32_t listen_fd, int32_t timeout_ms,
                              char *err_buf, int32_t err_cap) {
    (void)timeout_ms;
    if (listen_fd < 0) {
        set_errk(err_buf, err_cap, PION_IOERR_INVALID_INPUT, 0, "accept: invalid listen_fd");
        return -1;
    }
    set_errk(err_buf, err_cap, PION_IOERR_UNSUPPORTED, 0, "accept: std/dial does not support AF_UNIX on Windows");
    return -1;
}

int32_t pion_dial_unix_socketpair(int32_t *out_fds, char *err_buf, int32_t err_cap) {
    (void)out_fds;
    set_errk(err_buf, err_cap, PION_IOERR_UNSUPPORTED, 0, "socketpair: std/dial does not support AF_UNIX on Windows");
    return -1;
}

/* "<text> (wsaerr=N)" for a Winsock / Win32 error code, as UTF-8. */
static void win_err_text(DWORD err, char *out, size_t cap) {
    WCHAR wmsg[256];
    DWORD n = FormatMessageW(FORMAT_MESSAGE_FROM_SYSTEM | FORMAT_MESSAGE_IGNORE_INSERTS, NULL, err, 0, wmsg,
                             (DWORD)(sizeof(wmsg) / sizeof(wmsg[0])), NULL);
    while (n > 0 && (wmsg[n - 1] == L'\r' || wmsg[n - 1] == L'\n' || wmsg[n - 1] == L' ' || wmsg[n - 1] == L'.')) {
        wmsg[--n] = L'\0';
    }
    char umsg[512];
    if (n > 0 && WideCharToMultiByte(CP_UTF8, 0, wmsg, -1, umsg, (int)sizeof(umsg), NULL, NULL) > 0) {
        snprintf(out, cap, "%s (wsaerr=%lu)", umsg, (unsigned long)err);
    } else {
        snprintf(out, cap, "wsaerr=%lu", (unsigned long)err);
    }
}

/* Strict UTF-8 -> malloc'd UTF-16 (NULL on invalid UTF-8 or OOM). */
static WCHAR *utf8_to_wide(const char *s) {
    int n = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, s, -1, NULL, 0);
    if (n <= 0) return NULL;
    WCHAR *w = (WCHAR *)malloc((size_t)n * sizeof(WCHAR));
    if (!w) return NULL;
    if (MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, s, -1, w, n) != n) {
        free(w);
        return NULL;
    }
    return w;
}

/* Returns a connected blocking, non-inheritable socket with TCP_NODELAY, -2
 * when `timeout_ms` (> 0) elapsed, or -1 with a message in `err_buf`. Every
 * address is tried in order under one shared deadline; `timeout_ms <= 0`
 * waits as long as the OS does. */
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
    WSADATA wsa;
    int ws = WSAStartup(MAKEWORD(2, 2), &wsa);
    if (ws != 0) {
        char t[600];
        win_err_text((DWORD)ws, t, sizeof(t));
        set_errk(err_buf, err_cap, pion_ioerr_kind_from_win32((uint32_t)ws), ws, "connect to %s:%d: WSAStartup: %s", host,
                 (int)port, t);
        return -1;
    }
    WCHAR *whost = utf8_to_wide(host);
    if (!whost) {
        set_errk(err_buf, err_cap, PION_IOERR_INVALID_INPUT, 0, "connect to %s:%d: host is not valid UTF-8", host, (int)port);
        return -1;
    }
    /* The deadline counts from the call: name resolution cannot be
     * interrupted and may overrun it, but the time it takes is spent. */
    int64_t deadline = timeout_ms > 0 ? now_us() + (int64_t)timeout_ms * 1000 : 0;
    WCHAR wport[16];
    _snwprintf(wport, sizeof(wport) / sizeof(wport[0]), L"%d", (int)port);
    wport[15] = L'\0';
    ADDRINFOW hints;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    hints.ai_protocol = IPPROTO_TCP;
    ADDRINFOW *res = NULL;
    int gai = GetAddrInfoW(whost, wport, &hints, &res);
    free(whost);
    if (gai != 0 || !res) {
        char t[600];
        DWORD ge = (DWORD)(gai != 0 ? gai : WSAHOST_NOT_FOUND);
        win_err_text(ge, t, sizeof(t));
        set_errk(err_buf, err_cap, pion_ioerr_kind_from_gai((int)ge, 0), (int64_t)ge,
                 "connect to %s:%d: cannot resolve host: %s", host, (int)port, t);
        if (res) FreeAddrInfoW(res);
        return -1;
    }
    size_t n = 0;
    for (ADDRINFOW *ai = res; ai; ai = ai->ai_next) n++;
    DialTarget *in = (DialTarget *)calloc(n * 2, sizeof(DialTarget));
    if (!in) {
        FreeAddrInfoW(res);
        set_errk(err_buf, err_cap, PION_IOERR_OUT_OF_MEMORY, ERROR_NOT_ENOUGH_MEMORY, "connect to %s:%d: out of memory",
                 host, (int)port);
        return -1;
    }
    size_t k = 0;
    for (ADDRINFOW *ai = res; ai; ai = ai->ai_next, k++) {
        in[k].addr = ai->ai_addr;
        in[k].addr_len = (int)ai->ai_addrlen;
        in[k].family = ai->ai_family;
        in[k].blackhole = 0;
    }
    pion_dial_interleave(in, n, in + n);
    DialResult r;
    int64_t fd = pion_dial_connect_targets(in + n, n, deadline, &r);
    free(in);
    FreeAddrInfoW(res);
    if (fd >= 0) return (int32_t)fd;
    if (r.timed_out) {
        set_errk(err_buf, err_cap, PION_IOERR_TIMED_OUT, WSAETIMEDOUT, "connect to %s:%d timed out after %d ms", host,
                 (int)port, (int)timeout_ms);
        return -2;
    }
    char t[600];
    DWORD first_err = (DWORD)r.err;
    win_err_text(first_err, t, sizeof(t));
    set_errk(err_buf, err_cap, pion_ioerr_kind_from_win32(first_err), (int64_t)first_err, "connect to %s:%d failed: %s",
             host, (int)port, t);
    return -1;
}

/* ---- Happy Eyeballs core ------------------------------------------------- */

/* Monotonic microseconds (QueryPerformanceCounter): GetTickCount64 ticks in
 * 10-16 ms steps, which would let a deadline fire that much early. */
static int64_t now_us(void) {
    /* Read every time (cheap, constant after boot): a static cache would be
     * an unsynchronized write from concurrent first dials. */
    LARGE_INTEGER freq;
    QueryPerformanceFrequency(&freq);
    LARGE_INTEGER c;
    QueryPerformanceCounter(&c);
    return (int64_t)(c.QuadPart / freq.QuadPart) * 1000000 + (int64_t)(c.QuadPart % freq.QuadPart) * 1000000 / freq.QuadPart;
}

void pion_dial_interleave(const DialTarget *in, size_t n, DialTarget *out) {
    size_t o = 0, i6 = 0, i4 = 0;
    while (o < n) {
        while (i6 < n && in[i6].family != AF_INET6) i6++;
        if (i6 < n) out[o++] = in[i6++];
        if (o >= n) break;
        while (i4 < n && in[i4].family == AF_INET6) i4++;
        if (i4 < n) out[o++] = in[i4++];
    }
}

static SOCKET new_socket(int family) {
    return WSASocketW(family, SOCK_STREAM, IPPROTO_TCP, NULL, 0, WSA_FLAG_OVERLAPPED | WSA_FLAG_NO_HANDLE_INHERIT);
}

/* 1 connected at once, 0 in progress, -1 failed (`*err`). */
static int start_attempt(const DialTarget *t, SOCKET *out, DWORD *err) {
    u_long nb = 1;
    if (t->blackhole) {
        /* A listening socket is never writable nor in error: a connect whose
         * SYN is lost, the same on every platform. */
        SOCKET s = new_socket(AF_INET);
        if (s == INVALID_SOCKET) {
            *err = (DWORD)WSAGetLastError();
            return -1;
        }
        struct sockaddr_in a;
        memset(&a, 0, sizeof(a));
        a.sin_family = AF_INET;
        a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        if (bind(s, (struct sockaddr *)&a, sizeof(a)) != 0 || listen(s, 1) != 0 || ioctlsocket(s, FIONBIO, &nb) != 0) {
            *err = (DWORD)WSAGetLastError();
            closesocket(s);
            return -1;
        }
        *out = s;
        return 0;
    }
    SOCKET s = new_socket(t->family);
    if (s == INVALID_SOCKET) {
        *err = (DWORD)WSAGetLastError();
        return -1;
    }
    if (ioctlsocket(s, FIONBIO, &nb) != 0) {
        *err = (DWORD)WSAGetLastError();
        closesocket(s);
        return -1;
    }
    if (connect(s, (const struct sockaddr *)t->addr, t->addr_len) == 0) {
        *out = s;
        return 1;
    }
    int e = WSAGetLastError();
    if (e != WSAEWOULDBLOCK) {
        *err = (DWORD)e;
        closesocket(s);
        return -1;
    }
    *out = s;
    return 0;
}

/* A ready in-progress socket: 1 connected, 0 failed with `*err`. */
static int attempt_connected(SOCKET s, DWORD *err) {
    int soerr = 0;
    int sl = (int)sizeof(soerr);
    if (getsockopt(s, SOL_SOCKET, SO_ERROR, (char *)&soerr, &sl) != 0) soerr = WSAGetLastError();
    if (soerr != 0) {
        *err = (DWORD)soerr;
        return 0;
    }
    struct sockaddr_storage peer;
    int pl = (int)sizeof(peer);
    if (getpeername(s, (struct sockaddr *)&peer, &pl) != 0) {
        *err = (DWORD)WSAGetLastError();
        return 0;
    }
    return 1;
}

int64_t pion_dial_now_us(void) {
    return now_us();
}

int64_t pion_dial_connect_targets(const DialTarget *t, size_t n, int64_t deadline_us, DialResult *r) {
    r->timed_out = 0;
    r->err = 0;
    r->started = 0;
    int64_t deadline = deadline_us;
    SOCKET socks[DIAL_MAX_INFLIGHT];
    size_t idx[DIAL_MAX_INFLIGHT];
    size_t active = 0, next = 0;
    DWORD first_err = 0;
    size_t first_err_idx = (size_t)-1;
    int64_t next_start = 0;
    SOCKET winner = INVALID_SOCKET;
#define NOTE_FAIL(i, e)                                            \
    do {                                                           \
        if (first_err_idx == (size_t)-1 || (i) < first_err_idx) { \
            first_err_idx = (i);                                   \
            first_err = (e);                                       \
        }                                                          \
    } while (0)
    for (;;) {
        /* Start attempts: the first at once, then one per fallback delay or
         * as soon as none is in flight (a failure frees the turn). The clock
         * is read again before every start: a run of attempts that fail at
         * once must not outlive the deadline. */
        int64_t now = now_us();
        while (winner == INVALID_SOCKET && next < n && active < DIAL_MAX_INFLIGHT && (active == 0 || now >= next_start)) {
            if (deadline && now >= deadline) break;
            SOCKET s = INVALID_SOCKET;
            DWORD e = 0;
            int st = start_attempt(&t[next], &s, &e);
            r->started++;
            if (st == 1) {
                winner = s;
            } else if (st == 0) {
                socks[active] = s;
                idx[active] = next;
                active++;
                next_start = now + (int64_t)DIAL_FALLBACK_MS * 1000;
            } else {
                NOTE_FAIL(next, e);
                next_start = now; /* failed at once: the next may start now */
            }
            next++;
            now = now_us();
        }
        if (winner != INVALID_SOCKET) break;
        /* Every target tried and failed: the first one's error, whatever the
         * clock says now. */
        if (active == 0 && next >= n) break;
        if (deadline && now >= deadline) {
            r->timed_out = 1;
            break;
        }
        if (active == 0) continue;
        /* Microseconds, so select (which takes them) never returns early. */
        int64_t wait_us = -1;
        if (next < n && active < DIAL_MAX_INFLIGHT) wait_us = next_start > now ? next_start - now : 0;
        if (deadline) {
            int64_t w = deadline > now ? deadline - now : 0;
            if (wait_us < 0 || w < wait_us) wait_us = w;
        }
        fd_set wfds, efds;
        FD_ZERO(&wfds);
        FD_ZERO(&efds);
        for (size_t k = 0; k < active; k++) {
            FD_SET(socks[k], &wfds);
            FD_SET(socks[k], &efds);
        }
        struct timeval tv;
        struct timeval *tvp = NULL;
        if (wait_us >= 0) {
            tv.tv_sec = (long)(wait_us / 1000000);
            tv.tv_usec = (long)(wait_us % 1000000);
            tvp = &tv;
        }
        int sr = select(0, NULL, &wfds, &efds, tvp);
        if (sr == SOCKET_ERROR) {
            DWORD e = (DWORD)WSAGetLastError();
            if (e == WSAEINTR) continue;
            NOTE_FAIL(idx[0], e);
            for (size_t k = 0; k < active; k++) closesocket(socks[k]);
            active = 0;
            if (next >= n) break;
            continue;
        }
        if (sr == 0) continue;
        size_t keep = 0;
        for (size_t k = 0; k < active; k++) {
            int ready = FD_ISSET(socks[k], &wfds) || FD_ISSET(socks[k], &efds);
            if (winner == INVALID_SOCKET && ready) {
                DWORD e = 0;
                if (attempt_connected(socks[k], &e)) {
                    winner = socks[k];
                    continue;
                }
                NOTE_FAIL(idx[k], e);
                closesocket(socks[k]);
                next_start = now;
                continue;
            }
            socks[keep] = socks[k];
            idx[keep] = idx[k];
            keep++;
        }
        active = keep;
        if (winner != INVALID_SOCKET) break;
    }
#undef NOTE_FAIL
    for (size_t k = 0; k < active; k++) closesocket(socks[k]);
    if (winner != INVALID_SOCKET) {
        u_long nb = 0;
        if (ioctlsocket(winner, FIONBIO, &nb) != 0) {
            r->err = (long)WSAGetLastError();
            closesocket(winner);
            return -1;
        }
        BOOL one = TRUE;
        (void)setsockopt(winner, IPPROTO_TCP, TCP_NODELAY, (const char *)&one, (int)sizeof(one));
        return (int64_t)winner;
    }
    r->err = (long)(first_err ? first_err : WSAECONNREFUSED);
    return -1;
}

#endif /* _WIN32 */
