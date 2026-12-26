/* std/rand POSIX (macOS / iOS / Linux / Android) glue: the system CSPRNG.
 * Apple: arc4random_buf (kernel-seeded ChaCha20, never fails). Linux /
 * Android: the getrandom(2) syscall (blocks only until the kernel pool is
 * first initialized), falling back to /dev/urandom when the kernel has no
 * getrandom (ENOSYS, Linux < 3.17) or a seccomp filter refuses it (EPERM).
 * Linked only into programs that import `rand` (`[link.<os>] c_sources`). */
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
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "pion_ioerr.h"

#if defined(__linux__)
#include <sys/syscall.h>
#endif

#if !defined(__APPLE__)
/* Fills the std/ioerr record `buf` (`pion_ioerr.h`): the kind mapped from
 * `err`, `err` itself and `<ctx>: <strerror>`. */
static void set_errno_err(char *buf, int32_t cap, const char *ctx, int err) {
    char *m = pion_ioerr_tag(buf, cap, pion_ioerr_kind_from_errno(err), err);
    if (!m) return;
    snprintf(m, (size_t)(cap - PION_IOERR_HDR), "%s: %s", ctx, strerror(err));
}

static int fill_urandom(uint8_t *p, int64_t len, char *err_buf, int32_t err_cap) {
    int fd;
    do {
        fd = open("/dev/urandom", O_RDONLY | O_CLOEXEC);
    } while (fd < 0 && errno == EINTR);
    if (fd < 0) {
        set_errno_err(err_buf, err_cap, "open /dev/urandom failed", errno);
        return -1;
    }
    int64_t off = 0;
    while (off < len) {
        ssize_t n = read(fd, p + off, (size_t)(len - off > (1 << 20) ? (1 << 20) : len - off));
        if (n > 0) {
            off += n;
        } else if (n < 0 && errno == EINTR) {
            continue;
        } else {
            int e = n < 0 ? errno : EIO;
            close(fd);
            set_errno_err(err_buf, err_cap, "read /dev/urandom failed", e);
            return -1;
        }
    }
    close(fd);
    return 0;
}
#endif

int32_t pion_rand_fill(uint8_t *p, int64_t len, char *err_buf, int32_t err_cap) {
    if (len <= 0) return 0;
#if defined(__APPLE__)
    (void)err_buf;
    (void)err_cap;
    arc4random_buf(p, (size_t)len);
    return 0;
#else
#if defined(SYS_getrandom)
    int64_t off = 0;
    while (off < len) {
        size_t want = (size_t)(len - off > (1 << 20) ? (1 << 20) : len - off);
        long n = syscall(SYS_getrandom, p + off, want, 0);
        if (n > 0) {
            off += n;
            continue;
        }
        if (n < 0 && errno == EINTR) continue;
        if (n < 0 && (errno == ENOSYS || errno == EPERM)) return fill_urandom(p + off, len - off, err_buf, err_cap);
        set_errno_err(err_buf, err_cap, "getrandom failed", n < 0 ? errno : EIO);
        return -1;
    }
    return 0;
#else
    return fill_urandom(p, len, err_buf, err_cap);
#endif
#endif
}
