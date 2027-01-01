/* std/dial test-only entries (Windows), linked only by `pionc test std/dial`
 * (`[link.test.windows]`): the same entries as `dial_test_posix.c`. The
 * descriptor count is the process handle count (`GetProcessHandleCount`). */
#ifdef _WIN32

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "dial_internal.h"

int32_t pion_dial_test_unix_path_cap(void) {
    return 0;
}

int32_t pion_dial_test_unix_listen(char *path, int32_t cap) {
    (void)path;
    (void)cap;
    return -1;
}

int32_t pion_dial_test_unix_remove(char *path) {
    (void)path;
    return -1;
}

int32_t pion_dial_test_unix_mkpath(char *path, int32_t cap) {
    (void)path;
    (void)cap;
    return -1;
}

int32_t pion_dial_test_local_mkendpoint(char *buf, int32_t cap) {
    static volatile LONG seq = 0;
    if (!buf || cap <= 0) return -1;
    LONG s = InterlockedIncrement(&seq);
    DWORD pid = GetCurrentProcessId();
    int n = snprintf(buf, (size_t)cap, "\\\\.\\pipe\\pion_test_%lu_%ld", (unsigned long)pid, (long)s);
    if (n <= 0 || n >= cap) return -1;
    return (int32_t)n;
}

int32_t pion_dial_test_local_cleanup(char *buf) {
    (void)buf;
    return 0;
}

static void wsa_init(void) {
    static int done = 0;
    if (!done) {
        WSADATA d;
        if (WSAStartup(MAKEWORD(2, 2), &d) == 0) done = 1;
    }
}

/* Windows can spuriously return WSAENOBUFS once when an ephemeral port
 * allocation wraps past an occupied port (e.g. 65534); retry once with no
 * wait so genuine exhaustion still surfaces WSAENOBUFS. */
static int win_bind_once(SOCKET s, const struct sockaddr *addr, int len, int ephemeral) {
    int rc = bind(s, addr, len);
    if (rc != 0 && ephemeral && WSAGetLastError() == WSAENOBUFS) {
        rc = bind(s, addr, len);
    }
    return rc;
}

int32_t pion_dial_test_listen(int32_t v6, int32_t *port) {
    wsa_init();
    SOCKET s = WSASocketW(v6 ? AF_INET6 : AF_INET, SOCK_STREAM, IPPROTO_TCP, NULL, 0, WSA_FLAG_NO_HANDLE_INHERIT);
    if (s == INVALID_SOCKET) return -1;
    if (v6) {
        DWORD one = 1;
        (void)setsockopt(s, IPPROTO_IPV6, IPV6_V6ONLY, (const char *)&one, (int)sizeof(one));
        struct sockaddr_in6 a;
        memset(&a, 0, sizeof(a));
        a.sin6_family = AF_INET6;
        a.sin6_addr = in6addr_loopback;
        int l = (int)sizeof(a);
        if (win_bind_once(s, (struct sockaddr *)&a, (int)sizeof(a), a.sin6_port == 0) != 0 ||
            listen(s, 64) != 0 ||
            getsockname(s, (struct sockaddr *)&a, &l) != 0)
            goto fail;
        *port = ntohs(a.sin6_port);
    } else {
        struct sockaddr_in a;
        memset(&a, 0, sizeof(a));
        a.sin_family = AF_INET;
        a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        int l = (int)sizeof(a);
        if (win_bind_once(s, (struct sockaddr *)&a, (int)sizeof(a), a.sin_port == 0) != 0 ||
            listen(s, 64) != 0 ||
            getsockname(s, (struct sockaddr *)&a, &l) != 0)
            goto fail;
        *port = ntohs(a.sin_port);
    }
    return (int32_t)s;
fail:
    closesocket(s);
    return -1;
}

void pion_dial_test_close(int32_t fd) {
    if (fd >= 0) closesocket((SOCKET)(uintptr_t)(uint32_t)fd);
}

/* A thread that gets no processor until its attempt has an answer and the
 * fallback delay is over. */
static void hold_thread(int64_t s) {
    fd_set w, e;
    FD_ZERO(&w);
    FD_ZERO(&e);
    FD_SET((SOCKET)s, &w);
    FD_SET((SOCKET)s, &e);
    (void)select(0, NULL, &w, &e, NULL);
    Sleep(DIAL_FALLBACK_MS + 50);
}

int64_t pion_dial_test_connect_spec(const char *spec, int32_t timeout_ms, int32_t *err, int32_t *started) {
    wsa_init();
    DialTarget t[16];
    struct addrinfo *res[16];
    size_t n = 0;
    char buf[512];
    strncpy(buf, spec, sizeof(buf) - 1);
    buf[sizeof(buf) - 1] = '\0';
    char *save = NULL;
    for (char *tok = strtok_s(buf, ",", &save); tok && n < 16; tok = strtok_s(NULL, ",", &save)) {
        res[n] = NULL;
        memset(&t[n], 0, sizeof(t[n]));
        if (strncmp(tok, "held@", 5) == 0) {
            t[n].begun = hold_thread;
            tok += 5;
        }
        if (strcmp(tok, "bh") == 0) {
            t[n].blackhole = 1;
            t[n].family = AF_INET;
            n++;
            continue;
        }
        char *host = tok, *port = strrchr(tok, ':');
        if (!port) return -1;
        *port++ = '\0';
        if (host[0] == '[') {
            host++;
            char *close_b = strchr(host, ']');
            if (close_b) *close_b = '\0';
        }
        struct addrinfo hints;
        memset(&hints, 0, sizeof(hints));
        hints.ai_flags = AI_NUMERICHOST | AI_NUMERICSERV;
        hints.ai_socktype = SOCK_STREAM;
        if (getaddrinfo(host, port, &hints, &res[n]) != 0 || !res[n]) return -1;
        t[n].addr = res[n]->ai_addr;
        t[n].addr_len = (int)res[n]->ai_addrlen;
        t[n].family = res[n]->ai_family;
        n++;
    }
    DialResult r;
    int64_t fd = pion_dial_connect_targets(t, n, timeout_ms > 0 ? pion_dial_now_us() + (int64_t)timeout_ms * 1000 : 0, &r);
    for (size_t i = 0; i < n; i++) {
        if (res[i]) freeaddrinfo(res[i]);
    }
    *err = (int32_t)r.err;
    *started = (int32_t)r.started;
    if (fd >= 0) return fd;
    return r.timed_out ? -2 : -1;
}

static volatile LONG cancel_begun;

static void test_cancel_begun(int64_t fd) {
    (void)fd;
    InterlockedExchange(&cancel_begun, 1);
}

int32_t pion_dial_test_cancel_begun(int32_t reset) {
    if (reset) InterlockedExchange(&cancel_begun, 0);
    return InterlockedCompareExchange(&cancel_begun, 0, 0);
}

int32_t pion_dial_test_cancel_blackhole(int32_t wake_fd) {
    DialTarget t = {0};
    t.begun = test_cancel_begun;
    t.blackhole = 1;
    t.family = AF_INET;
    DialResult r;
    int64_t fd = pion_dial_connect_targets_cancel(&t, 1, pion_dial_now_us() + 5000000, &r, wake_fd);
    return fd == -1 && r.started == 1 && !r.timed_out;
}

/* `n` targets whose connect fails at once (a zero-length address), bounded by
 * `timeout_ms`: the deadline contract (no attempt after it; every target
 * failed -> the first error). Returns -1 (never connects). */
int32_t pion_dial_test_budget(int32_t n, int32_t timeout_ms, int32_t *started, int32_t *timed_out, int32_t *err) {
    static struct sockaddr_in a; /* never read: the length is 0 */
    DialTarget *t = (DialTarget *)calloc((size_t)n, sizeof(DialTarget));
    if (!t) return -2;
    for (int32_t i = 0; i < n; i++) {
        t[i].addr = &a;
        t[i].addr_len = 0;
        t[i].family = AF_INET;
    }
    DialResult r;
    int64_t fd = pion_dial_connect_targets(t, (size_t)n, timeout_ms > 0 ? pion_dial_now_us() + (int64_t)timeout_ms * 1000 : 0, &r);
    free(t);
    *started = (int32_t)r.started;
    *timed_out = r.timed_out;
    *err = (int32_t)r.err;
    return fd >= 0 ? 0 : -1;
}

/* Bit 1: blocking; bit 2: TCP_NODELAY set; bit 4: not inheritable. Windows
 * cannot read FIONBIO back: a peeking `recv` under a 1 ms SO_RCVTIMEO times
 * out on a blocking socket and fails with WSAEWOULDBLOCK on a non-blocking
 * one (the peer sends nothing in these tests). */
int32_t pion_dial_test_fd_state(int32_t fd) {
    SOCKET s = (SOCKET)(uintptr_t)(uint32_t)fd;
    int st = 0;
    DWORD tmo = 1;
    if (setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, (const char *)&tmo, (int)sizeof(tmo)) == 0) {
        char c;
        if (recv(s, &c, 1, MSG_PEEK) == SOCKET_ERROR && WSAGetLastError() == WSAETIMEDOUT) st |= 1;
        tmo = 0;
        (void)setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, (const char *)&tmo, (int)sizeof(tmo));
    }
    BOOL v = FALSE;
    int l = (int)sizeof(v);
    if (getsockopt(s, IPPROTO_TCP, TCP_NODELAY, (char *)&v, &l) == 0 && v) st |= 2;
    DWORD hf = 0;
    if (GetHandleInformation((HANDLE)s, &hf) && !(hf & HANDLE_FLAG_INHERIT)) st |= 4;
    return st;
}

int32_t pion_dial_test_open_fds(void) {
    DWORD n = 0;
    if (!GetProcessHandleCount(GetCurrentProcess(), &n)) return -1;
    return (int32_t)n;
}

int32_t pion_dial_test_accept(int32_t lfd) {
    SOCKET a = accept((SOCKET)(uintptr_t)(uint32_t)lfd, NULL, NULL);
    return a == INVALID_SOCKET ? -1 : (int32_t)a;
}

/* The WSA code of a refused connect. */
int32_t pion_dial_test_refused_code(void) {
    return WSAECONNREFUSED;
}

int32_t pion_dial_test_note(const char *line) {
    fprintf(stderr, "%s\n", line);
    fflush(stderr);
    return 0;
}

typedef struct {
    int active;
    int sync_refusals;
    int async_refusals;
    int attempts;
    int closes;
    int fake_now_active;
    int64_t fake_now;
    int64_t fake_deadline;
    int expire_on_async;
    int p2_select_script;
    int select_calls;
} DialTestHook;

static DialTestHook g_dial_hook;

static void dial_hook_reset(void) {
    memset(&g_dial_hook, 0, sizeof(g_dial_hook));
}

static void dial_hook_set(int sync_ref, int async_ref) {
    dial_hook_reset();
    g_dial_hook.active = 1;
    g_dial_hook.sync_refusals = sync_ref;
    g_dial_hook.async_refusals = async_ref;
}

static int64_t dial_hook_now_us(void) {
    return g_dial_hook.fake_now_active ? g_dial_hook.fake_now : pion_dial_now_us();
}

static void dial_hook_close_sock(SOCKET s) {
    if (g_dial_hook.active) g_dial_hook.closes++;
    closesocket(s);
}

static int dial_hook_connect_attempt(int *werr_out) {
    if (!g_dial_hook.active) return 0;
    g_dial_hook.attempts++;
    if (g_dial_hook.sync_refusals > 0) {
        g_dial_hook.sync_refusals--;
        *werr_out = WSAEADDRINUSE;
        return 1;
    }
    return 0;
}

static void dial_hook_async_soerr(int *soerr_inout) {
    if (g_dial_hook.active && *soerr_inout == 0 && g_dial_hook.async_refusals > 0) {
        g_dial_hook.async_refusals--;
        *soerr_inout = WSAEADDRINUSE;
        if (g_dial_hook.expire_on_async) {
            g_dial_hook.fake_now = g_dial_hook.fake_deadline;
        }
    }
}

static int dial_hook_select(int nfds, fd_set *rfds, fd_set *wfds, fd_set *efds, struct timeval *tvp) {
    if (!g_dial_hook.active || !g_dial_hook.p2_select_script) {
        return select(nfds, rfds, wfds, efds, tvp);
    }
    g_dial_hook.select_calls++;
    if (g_dial_hook.select_calls == 1) {
        /* Advance past DIAL_FALLBACK_MS so the second target starts at once. */
        g_dial_hook.fake_now = 1300000;
        WSASetLastError(WSAEINTR);
        return SOCKET_ERROR;
    }
    if (g_dial_hook.select_calls == 3) {
        WSASetLastError(WSAENETDOWN);
        return SOCKET_ERROR;
    }
    return select(nfds, rfds, wfds, efds, tvp);
}

#define DIAL_WIN_CONNECT_LINKAGE static
#define DIAL_WIN_CONNECT_NAME dial_win_connect_targets_test
#define DIAL_WIN_CONNECT_CANCEL_NAME dial_win_connect_targets_cancel_test
#define DIAL_WIN_NOW_US() dial_hook_now_us()
#define DIAL_WIN_CLOSE_SOCK(s) dial_hook_close_sock(s)
#define DIAL_WIN_HOOK_CONNECT_ATTEMPT(werr_out) dial_hook_connect_attempt(werr_out)
#define DIAL_WIN_HOOK_ASYNC_SOERR(soerr_inout) dial_hook_async_soerr(&(soerr_inout))
#define DIAL_WIN_HOOK_SELECT(nfds, rfds, wfds, efds, tvp) dial_hook_select((nfds), (rfds), (wfds), (efds), (tvp))
#include "dial_win_connect.h"

static int parse_test_targets(const char *spec, DialTarget *t, struct addrinfo **res, size_t cap, size_t *n_out) {
    size_t n = 0;
    char buf[512];
    strncpy(buf, spec, sizeof(buf) - 1);
    buf[sizeof(buf) - 1] = '\0';
    char *save = NULL;
    for (char *tok = strtok_s(buf, ",", &save); tok && n < cap; tok = strtok_s(NULL, ",", &save)) {
        res[n] = NULL;
        memset(&t[n], 0, sizeof(t[n]));
        if (strcmp(tok, "bh") == 0) {
            t[n].blackhole = 1;
            t[n].family = AF_INET;
            n++;
            continue;
        }
        char *host = tok, *port = strrchr(tok, ':');
        if (!port) return -1;
        *port++ = '\0';
        if (host[0] == '[') {
            host++;
            char *close_b = strchr(host, ']');
            if (close_b) *close_b = '\0';
        }
        struct addrinfo hints;
        memset(&hints, 0, sizeof(hints));
        hints.ai_flags = AI_NUMERICHOST | AI_NUMERICSERV;
        hints.ai_socktype = SOCK_STREAM;
        if (getaddrinfo(host, port, &hints, &res[n]) != 0 || !res[n]) {
            for (size_t i = 0; i < n; i++) {
                if (res[i]) freeaddrinfo(res[i]);
            }
            return -1;
        }
        t[n].addr = res[n]->ai_addr;
        t[n].addr_len = (int)res[n]->ai_addrlen;
        t[n].family = res[n]->ai_family;
        n++;
    }
    *n_out = n;
    return 0;
}

static int64_t connect_spec_hooked(const char *spec, int32_t timeout_ms, int32_t *err, int32_t *started, int32_t *timed_out) {
    DialTarget t[16];
    struct addrinfo *res[16];
    size_t n = 0;
    if (parse_test_targets(spec, t, res, 16, &n) != 0) return -1;
    DialResult r;
    int64_t dl = 0;
    if (g_dial_hook.fake_now_active) {
        dl = g_dial_hook.fake_deadline;
    } else if (timeout_ms > 0) {
        dl = pion_dial_now_us() + (int64_t)timeout_ms * 1000;
    }
    int64_t fd = dial_win_connect_targets_test(t, n, dl, &r);
    for (size_t i = 0; i < n; i++) {
        if (res[i]) freeaddrinfo(res[i]);
    }
    if (err) *err = (int32_t)r.err;
    if (started) *started = (int32_t)r.started;
    if (timed_out) *timed_out = (int32_t)r.timed_out;
    return fd;
}

int32_t pion_dial_test_addrinuse_retry(void) {
    int32_t port = 0;
    int32_t l = pion_dial_test_listen(0, &port);
    if (l < 0) return 1;
    char target[64];
    snprintf(target, sizeof(target), "127.0.0.1:%d", (int)port);

    /* Warm up Winsock and loopback handles via production pion_dial_connect_targets. */
    int32_t err = 0, started = 0, timed_out = 0;
    int64_t warm = pion_dial_test_connect_spec(target, 5000, &err, &started);
    if (warm < 0) {
        pion_dial_test_close(l);
        return 2;
    }
    pion_dial_test_close((int32_t)warm);
    int32_t fds0 = pion_dial_test_open_fds();

    static const struct {
        int32_t sync;
        int32_t async;
        int32_t want_ok;
        int32_t want_attempts;
    } cases[] = {
        {0, 0, 1, 1},
        {1, 0, 1, 2},
        {0, 1, 1, 2},
        {2, 0, 0, 2},
        {0, 2, 0, 2},
        {1, 1, 0, 2},
    };
    int32_t rc = 0;
    for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
        dial_hook_set(cases[i].sync, cases[i].async);
        err = 0;
        started = 0;
        timed_out = 0;
        int64_t fd = connect_spec_hooked(target, 5000, &err, &started, &timed_out);
        int32_t attempts = g_dial_hook.attempts;
        int32_t closes = g_dial_hook.closes;
        int32_t sync_left = g_dial_hook.sync_refusals;
        int32_t async_left = g_dial_hook.async_refusals;
        dial_hook_reset();
        int ok = (fd >= 0);
        if (ok != cases[i].want_ok ||
            timed_out != 0 ||
            started != cases[i].want_attempts ||
            attempts != cases[i].want_attempts ||
            sync_left != 0 || async_left != 0 ||
            closes != (ok ? attempts - 1 : attempts) ||
            (!ok && (fd != -1 || err != WSAEADDRINUSE)) ||
            (ok && (pion_dial_test_fd_state((int32_t)fd) & 7) != 7)) {
            fprintf(stderr,
                    "dial addrinuse case %zu failed: fd=%lld err=%d to=%d started=%d attempts=%d closes=%d sync_left=%d async_left=%d\n",
                    i, (long long)fd, (int)err, (int)timed_out, (int)started, (int)attempts, (int)closes,
                    (int)sync_left, (int)async_left);
            if (fd >= 0) pion_dial_test_close((int32_t)fd);
            rc = 10 + (int32_t)i;
            goto out;
        }
        if (fd >= 0) pion_dial_test_close((int32_t)fd);
    }

    /* Non-WSAEADDRINUSE error (refused port) is never retried. */
    dial_hook_set(0, 0);
    err = 0;
    started = 0;
    timed_out = 0;
    int64_t rfd = connect_spec_hooked("127.0.0.1:1", 5000, &err, &started, &timed_out);
    int32_t attempts = g_dial_hook.attempts;
    int32_t closes = g_dial_hook.closes;
    int32_t sync_left = g_dial_hook.sync_refusals;
    int32_t async_left = g_dial_hook.async_refusals;
    dial_hook_reset();
    if (rfd != -1 || timed_out != 0 || err != WSAECONNREFUSED || started != 1 || attempts != 1 || closes != 1) {
        fprintf(stderr, "dial refused case failed: fd=%lld err=%d to=%d started=%d attempts=%d closes=%d\n",
                (long long)rfd, (int)err, (int)timed_out, (int)started, (int)attempts, (int)closes);
        if (rfd >= 0) pion_dial_test_close((int32_t)rfd);
        rc = 20;
        goto out;
    }

    /* Two targets: target 0 exhausts its 2 sync WSAEADDRINUSE attempts and target 1 connects. */
    char pair_ok[128];
    snprintf(pair_ok, sizeof(pair_ok), "127.0.0.1:%d,127.0.0.1:%d", (int)port, (int)port);
    dial_hook_set(2, 0);
    err = 0;
    started = 0;
    timed_out = 0;
    int64_t pfd = connect_spec_hooked(pair_ok, 5000, &err, &started, &timed_out);
    attempts = g_dial_hook.attempts;
    closes = g_dial_hook.closes;
    sync_left = g_dial_hook.sync_refusals;
    async_left = g_dial_hook.async_refusals;
    dial_hook_reset();
    if (pfd < 0 || timed_out != 0 || started != 3 || attempts != 3 || closes != 2 || sync_left != 0 || async_left != 0) {
        fprintf(stderr, "dial pair fallback failed: fd=%lld err=%d to=%d started=%d attempts=%d closes=%d\n",
                (long long)pfd, (int)err, (int)timed_out, (int)started, (int)attempts, (int)closes);
        if (pfd >= 0) pion_dial_test_close((int32_t)pfd);
        rc = 21;
        goto out;
    }
    pion_dial_test_close((int32_t)pfd);

    /* Two targets: target 0 fails with sync+async WSAEADDRINUSE (2 attempts), target 1 fails refused;
     * first target's WSAEADDRINUSE error is preserved. */
    char pair_err[128];
    snprintf(pair_err, sizeof(pair_err), "127.0.0.1:%d,127.0.0.1:1", (int)port);
    dial_hook_set(1, 1);
    err = 0;
    started = 0;
    timed_out = 0;
    int64_t efd = connect_spec_hooked(pair_err, 5000, &err, &started, &timed_out);
    attempts = g_dial_hook.attempts;
    closes = g_dial_hook.closes;
    sync_left = g_dial_hook.sync_refusals;
    async_left = g_dial_hook.async_refusals;
    dial_hook_reset();
    if (efd != -1 || timed_out != 0 || err != WSAEADDRINUSE || started != 3 || attempts != 3 || closes != 3 ||
        sync_left != 0 || async_left != 0) {
        fprintf(stderr, "dial pair first-error failed: fd=%lld err=%d to=%d started=%d attempts=%d closes=%d\n",
                (long long)efd, (int)err, (int)timed_out, (int)started, (int)attempts, (int)closes);
        if (efd >= 0) pion_dial_test_close((int32_t)efd);
        rc = 22;
        goto out;
    }

    /* select() failure after a pending retry hit the deadline must still report timed_out=1. */
    char pair_to[128];
    snprintf(pair_to, sizeof(pair_to), "127.0.0.1:%d,bh", (int)port);
    dial_hook_set(0, 1);
    g_dial_hook.fake_now_active = 1;
    g_dial_hook.fake_now = 1000000;
    g_dial_hook.fake_deadline = 2000000;
    g_dial_hook.expire_on_async = 1;
    g_dial_hook.p2_select_script = 1;
    err = 0;
    started = 0;
    timed_out = 0;
    int64_t sfd = connect_spec_hooked(pair_to, 1000, &err, &started, &timed_out);
    attempts = g_dial_hook.attempts;
    closes = g_dial_hook.closes;
    async_left = g_dial_hook.async_refusals;
    int32_t scalls = g_dial_hook.select_calls;
    dial_hook_reset();
    if (sfd != -1 || timed_out != 1 || started != 2 || attempts != 1 || closes != 2 ||
        async_left != 0 || scalls != 3) {
        fprintf(stderr,
                "dial select-error retry timeout failed: fd=%lld err=%d to=%d started=%d attempts=%d closes=%d async_left=%d scalls=%d\n",
                (long long)sfd, (int)err, (int)timed_out, (int)started, (int)attempts, (int)closes,
                (int)async_left, (int)scalls);
        if (sfd >= 0) pion_dial_test_close((int32_t)sfd);
        rc = 23;
        goto out;
    }

    int32_t fds1 = pion_dial_test_open_fds();
    if (fds0 >= 0 && fds1 != fds0) {
        fprintf(stderr, "dial addrinuse leaked handles: %d -> %d\n", (int)fds0, (int)fds1);
        rc = 24;
    }

out:
    dial_hook_reset();
    pion_dial_test_close(l);
    return rc;
}

int32_t pion_dial_test_wait_ms_ceil(int64_t us) {
    return (int32_t)dial_wait_ms_ceil(us);
}

#endif /* _WIN32 */
