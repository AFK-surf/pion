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

#endif /* _WIN32 */
