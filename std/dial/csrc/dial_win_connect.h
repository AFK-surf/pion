/* Windows TCP connect retry helpers shared between `dial_win.c` (production,
 * zero hooks) and `dial_test_win.c` (`[link.test.windows]`, optional
 * deterministic hook macros). Not compiled standalone. */
#ifndef PION_DIAL_WIN_CONNECT_H
#define PION_DIAL_WIN_CONNECT_H

#ifndef DIAL_WIN_NOW_US
#define DIAL_WIN_NOW_US() now_us()
#endif
#ifndef DIAL_WIN_CLOSE_SOCK
#define DIAL_WIN_CLOSE_SOCK(s) closesocket(s)
#endif
#ifndef DIAL_WIN_HOOK_CONNECT_ATTEMPT
#define DIAL_WIN_HOOK_CONNECT_ATTEMPT(werr_out) (0)
#endif
#ifndef DIAL_WIN_HOOK_ASYNC_SOERR
#define DIAL_WIN_HOOK_ASYNC_SOERR(soerr_inout) do { (void)(soerr_inout); } while (0)
#endif
#ifndef DIAL_WIN_HOOK_SELECT
#define DIAL_WIN_HOOK_SELECT(nfds, rfds, wfds, efds, tvp) select((nfds), (rfds), (wfds), (efds), (tvp))
#endif
#ifndef DIAL_WIN_CONNECT_LINKAGE
#define DIAL_WIN_CONNECT_LINKAGE
#endif
#ifndef DIAL_WIN_CONNECT_CANCEL_NAME
#define DIAL_WIN_CONNECT_CANCEL_NAME pion_dial_connect_targets_cancel
#endif
#ifndef DIAL_WIN_CONNECT_NAME
#define DIAL_WIN_CONNECT_NAME pion_dial_connect_targets
#endif

static int dial_woken(int wake_fd) {
    if (wake_fd < 0) return 0;
    fd_set set;
    FD_ZERO(&set);
    FD_SET((SOCKET)wake_fd, &set);
    struct timeval zero = {0, 0};
    return select(0, &set, NULL, NULL, &zero) != 0;
}

static SOCKET dial_win_new_socket(int family) {
    return WSASocketW(family, SOCK_STREAM, IPPROTO_TCP, NULL, 0, WSA_FLAG_OVERLAPPED | WSA_FLAG_NO_HANDLE_INHERIT);
}

/* Windows can spuriously return WSAENOBUFS once when an ephemeral port
 * allocation wraps past an occupied port (e.g. 65534); retry once with no
 * wait so genuine exhaustion still surfaces WSAENOBUFS.
 *
 * Separately, when port 65534 is only in TIME_WAIT (no live socket), Windows
 * resets its ephemeral port counter automatically and can hand out port 49152
 * even when a TIME_WAIT tuple to the same destination already holds it;
 * connect() then fails with WSAEADDRINUSE (synchronously or via SO_ERROR), and
 * retrying on the same socket keeps failing with the same port. Closing it and
 * retrying once on a fresh socket obtains the next port. */
static int dial_win_bind_once(SOCKET s, const struct sockaddr *addr, int len, int ephemeral) {
    int rc = bind(s, addr, len);
    if (rc != 0 && ephemeral && WSAGetLastError() == WSAENOBUFS) {
        rc = bind(s, addr, len);
    }
    return rc;
}

static int dial_win_connect_once(SOCKET s, const struct sockaddr *addr, int len) {
    int rc = connect(s, addr, len);
    if (rc != 0 && WSAGetLastError() == WSAENOBUFS) {
        rc = connect(s, addr, len);
    }
    return rc;
}

/* SIO_TCP_INITIAL_RTO and its parameters (mstcpip.h), spelled out because
 * headers hide them behind NTDDI_VERSION or lack them. */
#define DIAL_SIO_TCP_INITIAL_RTO 0x98000011ul /* _WSAIOW(IOC_VENDOR, 17) */
#define DIAL_NO_SYN_RETRANSMISSIONS ((UCHAR)-2)
typedef struct {
    USHORT rtt; /* 0: the system's own */
    UCHAR max_syn_retransmissions;
} DialInitialRto;

/* Windows answers a refused connect by sending the SYN again and reports the
 * refusal only after about 2 s. Nothing gets lost on the way to a loopback
 * address, so the first answer is the answer there: no retransmission, and a
 * port where nobody listens is refused at once, as on POSIX (libuv does the
 * same). "None" is a value that Windows knows from 10 1709 (build 16299) on;
 * an older one would take it for 254 retransmissions, so its version is asked
 * first. Where the option cannot be set, the connect goes on without it. */
static void dial_win_ask_loopback_once(SOCKET s, const DialTarget *t) {
    if (t->family == AF_INET && t->addr_len >= (int)sizeof(struct sockaddr_in)) {
        const struct sockaddr_in *a = (const struct sockaddr_in *)t->addr;
        if ((ntohl(a->sin_addr.s_addr) >> 24) != 127) return;
    } else if (t->family == AF_INET6 && t->addr_len >= (int)sizeof(struct sockaddr_in6)) {
        const struct sockaddr_in6 *a = (const struct sockaddr_in6 *)t->addr;
        if (!IN6_IS_ADDR_LOOPBACK(&a->sin6_addr)) return;
    } else {
        return;
    }
    HMODULE ntdll = GetModuleHandleW(L"ntdll.dll");
    FARPROC proc = ntdll ? GetProcAddress(ntdll, "RtlGetVersion") : NULL;
    if (!proc) return;
    LONG(WINAPI *get)(OSVERSIONINFOW *) = (LONG(WINAPI *)(OSVERSIONINFOW *))(void (*)(void))proc;
    OSVERSIONINFOW v;
    memset(&v, 0, sizeof(v));
    v.dwOSVersionInfoSize = sizeof(v);
    if (get(&v) != 0 || v.dwMajorVersion < 10 || (v.dwMajorVersion == 10 && v.dwBuildNumber < 16299)) return;
    DialInitialRto p;
    memset(&p, 0, sizeof(p));
    p.max_syn_retransmissions = DIAL_NO_SYN_RETRANSMISSIONS;
    DWORD got = 0;
    (void)WSAIoctl(s, DIAL_SIO_TCP_INITIAL_RTO, &p, (DWORD)sizeof(p), NULL, 0, &got, NULL, NULL);
}

/* 1 connected at once, 0 in progress, -1 failed (`*err`). When `from_connect`
 * is non-NULL, `*from_connect` is set to 1 iff `*err` came from connect(). */
static int dial_win_start_attempt(const DialTarget *t, SOCKET *out, DWORD *err, int *from_connect) {
    if (from_connect) *from_connect = 0;
    u_long nb = 1;
    if (t->blackhole) {
        /* A listening socket is never writable nor in error: a connect whose
         * SYN is lost, the same on every platform. */
        SOCKET s = dial_win_new_socket(AF_INET);
        if (s == INVALID_SOCKET) {
            *err = (DWORD)WSAGetLastError();
            return -1;
        }
        struct sockaddr_in a;
        memset(&a, 0, sizeof(a));
        a.sin_family = AF_INET;
        a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        if (dial_win_bind_once(s, (struct sockaddr *)&a, (int)sizeof(a), a.sin_port == 0) != 0 ||
            listen(s, 1) != 0 || ioctlsocket(s, FIONBIO, &nb) != 0) {
            *err = (DWORD)WSAGetLastError();
            DIAL_WIN_CLOSE_SOCK(s);
            return -1;
        }
        if (t->begun) t->begun((int64_t)s);
        *out = s;
        return 0;
    }
    SOCKET s = dial_win_new_socket(t->family);
    if (s == INVALID_SOCKET) {
        *err = (DWORD)WSAGetLastError();
        return -1;
    }
    if (ioctlsocket(s, FIONBIO, &nb) != 0) {
        *err = (DWORD)WSAGetLastError();
        DIAL_WIN_CLOSE_SOCK(s);
        return -1;
    }
    dial_win_ask_loopback_once(s, t);
    int hook_err = 0;
    (void)hook_err;
    if (DIAL_WIN_HOOK_CONNECT_ATTEMPT(&hook_err)) {
        if (from_connect) *from_connect = 1;
        *err = (DWORD)hook_err;
        DIAL_WIN_CLOSE_SOCK(s);
        return -1;
    }
    if (dial_win_connect_once(s, (const struct sockaddr *)t->addr, t->addr_len) == 0) {
        *out = s;
        return 1;
    }
    int e = WSAGetLastError();
    if (e != WSAEWOULDBLOCK) {
        if (from_connect) *from_connect = 1;
        *err = (DWORD)e;
        DIAL_WIN_CLOSE_SOCK(s);
        return -1;
    }
    if (t->begun) t->begun((int64_t)s);
    *out = s;
    return 0;
}

/* A ready in-progress socket: 1 connected, 0 failed with `*err`. When
 * `from_soerr` is non-NULL, `*from_soerr` is set to 1 iff `*err` came from
 * SO_ERROR. */
static int dial_win_attempt_connected(SOCKET s, DWORD *err, int *from_soerr) {
    if (from_soerr) *from_soerr = 0;
    int soerr = 0;
    int sl = (int)sizeof(soerr);
    if (getsockopt(s, SOL_SOCKET, SO_ERROR, (char *)&soerr, &sl) != 0) {
        *err = (DWORD)WSAGetLastError();
        return 0;
    }
    DIAL_WIN_HOOK_ASYNC_SOERR(soerr);
    if (soerr != 0) {
        if (from_soerr) *from_soerr = 1;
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

DIAL_WIN_CONNECT_LINKAGE int64_t DIAL_WIN_CONNECT_CANCEL_NAME(
    const DialTarget *t, size_t n, int64_t deadline_us, DialResult *r, int wake_fd) {
    r->timed_out = 0;
    r->err = 0;
    r->started = 0;
    int64_t deadline = deadline_us;
    SOCKET socks[DIAL_MAX_INFLIGHT];
    size_t idx[DIAL_MAX_INFLIGHT];
    uint8_t retried[DIAL_MAX_INFLIGHT];
    size_t active = 0, next = 0;
    DWORD first_err = 0;
    size_t first_err_idx = (size_t)-1;
    int retry_timed_out = 0;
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
         * is read again after every start: a run of attempts that fail at once
         * must not outlive the deadline, and one that is under way has its
         * whole delay from then on. So the wait below asks it before the next
         * one may start, however long this thread was held up meanwhile. */
        if (dial_woken(wake_fd)) break;
        int64_t now = DIAL_WIN_NOW_US();
        while (winner == INVALID_SOCKET && next < n && active < DIAL_MAX_INFLIGHT && (active == 0 || now >= next_start)) {
            if (dial_woken(wake_fd) || (deadline && now >= deadline)) break;
            SOCKET s = INVALID_SOCKET;
            DWORD e = 0;
            int from_connect = 0;
            int st = dial_win_start_attempt(&t[next], &s, &e, &from_connect);
            r->started++;
            now = DIAL_WIN_NOW_US();
            uint8_t did_retry = 0;
            if (st == -1 && from_connect && e == WSAEADDRINUSE) {
                if (dial_woken(wake_fd) || (deadline && now >= deadline)) break;
                did_retry = 1;
                from_connect = 0;
                e = 0;
                st = dial_win_start_attempt(&t[next], &s, &e, &from_connect);
                r->started++;
                now = DIAL_WIN_NOW_US();
            }
            if (st == 1) {
                winner = s;
            } else if (st == 0) {
                socks[active] = s;
                idx[active] = next;
                retried[active] = did_retry;
                active++;
                next_start = now + (int64_t)DIAL_FALLBACK_MS * 1000;
            } else {
                NOTE_FAIL(next, e);
                next_start = now; /* failed at once: the next may start now */
            }
            next++;
        }
        if (winner != INVALID_SOCKET) break;
        /* Every target tried and failed: the first one's error, whatever the
         * clock says now, unless a pending retry hit the deadline. */
        if (active == 0 && next >= n) {
            if (retry_timed_out) r->timed_out = 1;
            break;
        }
        int late = deadline && now >= deadline;
        if (active == 0) { /* only the deadline keeps a target from its turn */
            r->timed_out = 1;
            break;
        }
        /* Microseconds, so select (which takes them) never returns early. */
        int64_t wait_us = -1;
        if (next < n && active < DIAL_MAX_INFLIGHT) wait_us = next_start > now ? next_start - now : 0;
        if (deadline) {
            int64_t w = deadline > now ? deadline - now : 0;
            if (wait_us < 0 || w < wait_us) wait_us = w;
        }
        fd_set wfds, efds, rfds;
        FD_ZERO(&rfds);
        if (wake_fd >= 0) FD_SET((SOCKET)wake_fd, &rfds);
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
        int sr = DIAL_WIN_HOOK_SELECT(0, wake_fd >= 0 ? &rfds : NULL, &wfds, &efds, tvp);
        if (sr > 0 && wake_fd >= 0 && FD_ISSET((SOCKET)wake_fd, &rfds)) break;
        if (sr == SOCKET_ERROR) {
            DWORD e = (DWORD)WSAGetLastError();
            if (e == WSAEINTR) continue;
            NOTE_FAIL(idx[0], e);
            for (size_t k = 0; k < active; k++) DIAL_WIN_CLOSE_SOCK(socks[k]);
            active = 0;
            continue;
        }
        if (sr == 0) {
            if (!late) continue;
            r->timed_out = 1; /* asked after the deadline, and none has an answer */
            break;
        }
        size_t keep = 0;
        for (size_t k = 0; k < active; k++) {
            int ready = FD_ISSET(socks[k], &wfds) || FD_ISSET(socks[k], &efds);
            if (winner == INVALID_SOCKET && ready) {
                DWORD e = 0;
                int from_soerr = 0;
                if (dial_win_attempt_connected(socks[k], &e, &from_soerr)) {
                    winner = socks[k];
                    continue;
                }
                DIAL_WIN_CLOSE_SOCK(socks[k]);
                if (from_soerr && e == WSAEADDRINUSE && !retried[k] && !dial_woken(wake_fd)) {
                    now = DIAL_WIN_NOW_US();
                    if (deadline && now >= deadline) {
                        retry_timed_out = 1;
                        continue;
                    }
                    SOCKET ns = INVALID_SOCKET;
                    DWORD ne = 0;
                    int from_connect = 0;
                    int st = dial_win_start_attempt(&t[idx[k]], &ns, &ne, &from_connect);
                    r->started++;
                    now = DIAL_WIN_NOW_US();
                    if (st == 1) {
                        winner = ns;
                        continue;
                    } else if (st == 0) {
                        socks[keep] = ns;
                        idx[keep] = idx[k];
                        retried[keep] = 1;
                        keep++;
                        continue;
                    }
                    e = ne;
                }
                NOTE_FAIL(idx[k], e);
                next_start = now;
                continue;
            }
            socks[keep] = socks[k];
            idx[keep] = idx[k];
            retried[keep] = retried[k];
            keep++;
        }
        active = keep;
        if (winner != INVALID_SOCKET) break;
    }
#undef NOTE_FAIL
    for (size_t k = 0; k < active; k++) DIAL_WIN_CLOSE_SOCK(socks[k]);
    if (winner != INVALID_SOCKET) {
        u_long nb = 0;
        if (ioctlsocket(winner, FIONBIO, &nb) != 0) {
            r->err = (long)WSAGetLastError();
            DIAL_WIN_CLOSE_SOCK(winner);
            return -1;
        }
        BOOL one = TRUE;
        (void)setsockopt(winner, IPPROTO_TCP, TCP_NODELAY, (const char *)&one, (int)sizeof(one));
        return (int64_t)winner;
    }
    r->err = (long)(first_err ? first_err : WSAECONNREFUSED);
    return -1;
}

DIAL_WIN_CONNECT_LINKAGE int64_t DIAL_WIN_CONNECT_NAME(
    const DialTarget *t, size_t n, int64_t deadline_us, DialResult *r) {
    return DIAL_WIN_CONNECT_CANCEL_NAME(t, n, deadline_us, r, -1);
}

#endif /* PION_DIAL_WIN_CONNECT_H */
