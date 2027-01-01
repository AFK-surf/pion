/* std/dial test-only entries (POSIX), linked only by `pionc test std/dial`
 * (`[link.test.<os>]`): listeners, a connect over an explicit target list
 * (with black holes), the state of a returned socket and the open
 * descriptor count. */
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#ifdef __APPLE__
#ifndef _DARWIN_C_SOURCE
#define _DARWIN_C_SOURCE
#endif
#endif

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

#include "dial_internal.h"

int32_t pion_dial_test_unix_path_cap(void) {
    struct sockaddr_un sa;
    return (int32_t)sizeof(sa.sun_path);
}

/* Bind the longest terminated path, independent of TMPDIR's length. */
int32_t pion_dial_test_unix_listen(char *path, int32_t cap) {
    char dir[] = "/tmp/pion-dial-XXXXXX";
    struct sockaddr_un sa = {0};
    if (cap < (int32_t)sizeof(sa.sun_path) || !mkdtemp(dir)) return -1;
    sa.sun_family = AF_UNIX;
#ifdef __APPLE__
    sa.sun_len = sizeof(sa);
#endif
    memcpy(sa.sun_path, dir, sizeof(dir) - 1);
    sa.sun_path[sizeof(dir) - 1] = '/';
    memset(sa.sun_path + sizeof(dir), 's', sizeof(sa.sun_path) - sizeof(dir) - 1);
    int s = socket(AF_UNIX, SOCK_STREAM, 0);
    if (s < 0 || bind(s, (struct sockaddr *)&sa, sizeof(sa)) != 0 || listen(s, 1) != 0) {
        if (s >= 0) close(s);
        unlink(sa.sun_path);
        rmdir(dir);
        return -1;
    }
    memcpy(path, sa.sun_path, sizeof(sa.sun_path));
    return s;
}

int32_t pion_dial_test_unix_remove(char *path) {
    char *slash = strrchr(path, '/');
    if (!slash) return -1;
    int rc = unlink(path);
    *slash = '\0';
    return rmdir(path) == 0 ? rc : -1;
}

int32_t pion_dial_test_unix_mkpath(char *path, int32_t cap) {
    char dir[] = "/tmp/pion-dial-XXXXXX";
    const char suffix[] = "/sock";
    size_t need = (sizeof(dir) - 1) + (sizeof(suffix) - 1) + 1;
    if (!path || cap < (int32_t)need || !mkdtemp(dir)) return -1;
    memcpy(path, dir, sizeof(dir) - 1);
    memcpy(path + (sizeof(dir) - 1), suffix, sizeof(suffix));
    return (int32_t)(need - 1);
}

int32_t pion_dial_test_local_mkendpoint(char *buf, int32_t cap) {
    return pion_dial_test_unix_mkpath(buf, cap);
}

int32_t pion_dial_test_local_cleanup(char *buf) {
    if (!buf || !buf[0]) return -1;
    char *slash = strrchr(buf, '/');
    if (!slash) return -1;
    int rc = unlink(buf);
    if (rc != 0 && errno != ENOENT) return -1;
    *slash = '\0';
    int dr = rmdir(buf);
    return (dr == 0 || errno == ENOENT) ? 0 : -1;
}

/* A listening socket on the loopback address of `v6` (::1) or 127.0.0.1,
 * port chosen by the OS into *port; -1 when that family is unavailable. */
int32_t pion_dial_test_listen(int32_t v6, int32_t *port) {
    int s = socket(v6 ? AF_INET6 : AF_INET, SOCK_STREAM, 0);
    if (s < 0) return -1;
    int one = 1;
    (void)setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    if (v6) {
        (void)setsockopt(s, IPPROTO_IPV6, IPV6_V6ONLY, &one, sizeof(one));
        struct sockaddr_in6 a;
        memset(&a, 0, sizeof(a));
        a.sin6_family = AF_INET6;
        a.sin6_addr = in6addr_loopback;
        if (bind(s, (struct sockaddr *)&a, sizeof(a)) != 0) goto fail;
        socklen_t l = sizeof(a);
        if (listen(s, 64) != 0 || getsockname(s, (struct sockaddr *)&a, &l) != 0) goto fail;
        *port = ntohs(a.sin6_port);
    } else {
        struct sockaddr_in a;
        memset(&a, 0, sizeof(a));
        a.sin_family = AF_INET;
        a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        if (bind(s, (struct sockaddr *)&a, sizeof(a)) != 0) goto fail;
        socklen_t l = sizeof(a);
        if (listen(s, 64) != 0 || getsockname(s, (struct sockaddr *)&a, &l) != 0) goto fail;
        *port = ntohs(a.sin_port);
    }
    return s;
fail:
    close(s);
    return -1;
}

void pion_dial_test_close(int32_t fd) {
    if (fd >= 0) close(fd);
}

/* A thread that gets no processor until its attempt has an answer and the
 * fallback delay is over. */
static void hold_thread(int64_t fd) {
    struct pollfd p = {(int)fd, POLLOUT, 0};
    (void)poll(&p, 1, -1);
    (void)poll(NULL, 0, DIAL_FALLBACK_MS + 50);
}

/* `spec`: comma-separated targets, each `bh` (a black hole), `ip:port` or
 * `[ip6]:port`, tried in the given order (no interleaving); `held@` before an
 * address holds the thread up right after that attempt began. Returns the
 * socket, -2 on timeout, -1 on failure; `*err` the first failure's errno. */
int64_t pion_dial_test_connect_spec(const char *spec, int32_t timeout_ms, int32_t *err, int32_t *started) {
    DialTarget t[16];
    struct addrinfo *res[16];
    size_t n = 0;
    char buf[512];
    strncpy(buf, spec, sizeof(buf) - 1);
    buf[sizeof(buf) - 1] = '\0';
    for (char *tok = strtok(buf, ","); tok && n < 16; tok = strtok(NULL, ",")) {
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

static int cancel_begun;

static void test_cancel_begun(int64_t fd) {
    (void)fd;
    __atomic_store_n(&cancel_begun, 1, __ATOMIC_RELEASE);
}

int32_t pion_dial_test_cancel_begun(int32_t reset) {
    if (reset) __atomic_store_n(&cancel_begun, 0, __ATOMIC_RELEASE);
    return __atomic_load_n(&cancel_begun, __ATOMIC_ACQUIRE);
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

/* Bit 1: blocking; bit 2: TCP_NODELAY set; bit 4: close-on-exec. */
int32_t pion_dial_test_fd_state(int32_t fd) {
    int st = 0;
    int fl = fcntl(fd, F_GETFL, 0);
    if (fl >= 0 && !(fl & O_NONBLOCK)) st |= 1;
    int v = 0;
    socklen_t l = sizeof(v);
    if (getsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &v, &l) == 0 && v) st |= 2;
    int fdf = fcntl(fd, F_GETFD, 0);
    if (fdf >= 0 && (fdf & FD_CLOEXEC)) st |= 4;
    return st;
}

/* Open descriptors of this process (`/dev/fd` entries), -1 if unknown. */
int32_t pion_dial_test_open_fds(void) {
    DIR *d = opendir("/dev/fd");
    if (!d) return -1;
    int n = 0;
    struct dirent *e;
    while ((e = readdir(d)) != NULL) {
        if (e->d_name[0] != '.') n++;
    }
    closedir(d);
    return n - 1; /* the DIR's own descriptor */
}

/* Accepts one pending connection (for a peer that must be served). */
int32_t pion_dial_test_accept(int32_t lfd) {
    return accept(lfd, NULL, NULL);
}

#include <stdio.h>

/* The errno of a refused connect. */
int32_t pion_dial_test_refused_code(void) {
    return ECONNREFUSED;
}

/* One greppable stderr line (kept in CI logs) for a skipped case. */
int32_t pion_dial_test_note(const char *line) {
    fprintf(stderr, "%s\n", line);
    fflush(stderr);
    return 0;
}

/* Windows-only WSAEADDRINUSE retry state-machine test. */
int32_t pion_dial_test_addrinuse_retry(void) {
    return 0;
}

int32_t pion_dial_test_wait_ms_ceil(int64_t us) {
    return (int32_t)dial_wait_ms_ceil(us);
}
