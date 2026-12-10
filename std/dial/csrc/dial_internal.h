/* std/dial internals shared by the platform glue and its test-only entries
 * (`[link.test.<os>]`): the Happy Eyeballs connect over a list of targets. */
#ifndef PION_DIAL_INTERNAL_H
#define PION_DIAL_INTERNAL_H

#include <stddef.h>
#include <stdint.h>

/* RFC 8305 §5 Connection Attempt Delay: the next address is tried this long
 * after the previous attempt started, or at once when an attempt fails. */
#define DIAL_FALLBACK_MS 250
/* At most this many connects in flight at once. */
#define DIAL_MAX_INFLIGHT 8

/* One address to try. `blackhole` (tests only): an attempt that never
 * completes (a listening socket stands in for a connect whose SYN is lost). */
typedef struct {
    const void *addr; /* struct sockaddr * */
    int addr_len;
    int family;
    int blackhole;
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

/* Connects to the first of `t` (already ordered) that answers, starting the
 * next one DIAL_FALLBACK_MS after the previous or as soon as one fails, every
 * attempt bounded only by `timeout_ms` (> 0; <= 0 = no deadline). Returns the
 * connected socket (blocking, TCP_NODELAY, close-on-exec / non-inheritable;
 * every other attempt closed) or -1 with `r` filled. */
int64_t pion_dial_connect_targets(const DialTarget *t, size_t n, int32_t timeout_ms, DialResult *r);

#endif
