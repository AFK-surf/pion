/* std/dial internals shared by the platform glue and its test-only entries
 * (`[link.test.<os>]`): the Happy Eyeballs connect over a list of targets. */
#ifndef PION_DIAL_INTERNAL_H
#define PION_DIAL_INTERNAL_H

#include <stddef.h>
#include <stdint.h>

/* Filesystem-path Unix stream socket, or a structured error (Unsupported
 * on Windows). The caller owns the descriptor(s). */
int32_t pion_dial_unix_connect(const char *path, int32_t path_len, int32_t timeout_ms,
                               char *err_buf, int32_t err_cap);
int32_t pion_dial_unix_listen(const char *path, int32_t path_len, int32_t backlog,
                              char *err_buf, int32_t err_cap);
int32_t pion_dial_unix_accept(int32_t listen_fd, int32_t timeout_ms,
                              char *err_buf, int32_t err_cap);
int32_t pion_dial_unix_socketpair(int32_t *out_fds, char *err_buf, int32_t err_cap);

/* Cross-platform local stream IPC (POSIX AF_UNIX, Windows Named Pipe).
 * Returns an opaque non-negative / non-(-1) int64_t handle on success, or -1
 * on error (with `err_buf` filled). */
int64_t pion_dial_local_listen(const char *endpoint, int32_t endpoint_len,
                               char *err_buf, int32_t err_cap);
int64_t pion_dial_local_accept(int64_t listener_handle, int32_t timeout_ms,
                               char *err_buf, int32_t err_cap);
int64_t pion_dial_local_connect(const char *endpoint, int32_t endpoint_len, int32_t timeout_ms,
                                char *err_buf, int32_t err_cap);
int32_t pion_dial_local_read(int64_t conn_handle, void *buf, int32_t max_bytes, int32_t timeout_ms,
                             char *err_buf, int32_t err_cap);
int32_t pion_dial_local_write(int64_t conn_handle, const void *buf, int32_t len,
                              char *err_buf, int32_t err_cap);
int32_t pion_dial_local_write_all(int64_t conn_handle, const void *buf, int32_t len,
                                  char *err_buf, int32_t err_cap);
void pion_dial_local_close(int64_t conn_handle);
void pion_dial_local_listener_close(int64_t listener_handle);

/* RFC 8305 §5 Connection Attempt Delay: the next address is tried this long
 * after the previous attempt started, or at once when an attempt fails. */
#define DIAL_FALLBACK_MS 250
/* At most this many connects in flight at once. */
#define DIAL_MAX_INFLIGHT 8

/* One address to try. Tests only: `blackhole`, an attempt that never completes
 * (a listening socket stands in for a connect whose SYN is lost), and `begun`,
 * called with the socket right after its attempt began: there a test keeps the
 * dialling thread from going on. */
typedef struct {
    const void *addr; /* struct sockaddr * */
    int addr_len;
    int family;
    int blackhole;
    void (*begun)(int64_t fd);
} DialTarget;

/* Outcome of pion_dial_connect_targets. */
typedef struct {
    int timed_out;  /* the deadline passed with attempts still pending */
    long err;       /* errno / WSA code of the first target (in try order) that failed */
    size_t started; /* attempts started (tests) */
} DialResult;

/* Orders `in` for Happy Eyeballs into `out` (same length): IPv6 first, address
 * families interleaved, the order within a family kept. */
void pion_dial_interleave(const DialTarget *in, size_t n, DialTarget *out);

/* The monotonic clock deadlines are kept in, microseconds. */
int64_t pion_dial_now_us(void);

/* A wait in microseconds as a millisecond timeout, rounded up (never early),
 * clamped to [0, INT32_MAX] without overflowing near INT64_MAX. */
static inline int dial_wait_ms_ceil(int64_t us) {
    if (us <= 0) return 0;
    int64_t ms = 1 + (us - 1) / 1000;
    return ms > 0x7fffffff ? 0x7fffffff : (int)ms;
}

/* Connects to the first of `t` (already ordered) that answers, starting the
 * next one DIAL_FALLBACK_MS after the previous or as soon as one fails, every
 * attempt bounded only by `deadline_us` (pion_dial_now_us() time; 0 = none).
 * No attempt starts at or after the deadline. The clock alone decides nothing:
 * the attempts in flight are asked before the next one starts and before the
 * dial times out, since one may have connected while this thread was held up.
 * Returns the connected socket
 * (blocking, TCP_NODELAY for TCP, close-on-exec / non-inheritable; every other
 * attempt closed) or -1 with `r` filled: every target failed -> `err` is the
 * first target's error, even when the last failure arrived after the
 * deadline; the deadline came first -> `timed_out`. */
int64_t pion_dial_connect_targets(const DialTarget *t, size_t n, int64_t deadline_us, DialResult *r);

int64_t pion_dial_connect_targets_cancel(const DialTarget *t, size_t n, int64_t deadline_us, DialResult *r,
                                         int wake_fd);

#endif
