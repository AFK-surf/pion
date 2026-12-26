/* std/ioerr test-only entries, linked only by `pionc test std/ioerr`
 * (`[link.test]`): feed raw error numbers to the header's mapping and look up
 * this platform's value of an errno constant by name. */
#ifndef _GNU_SOURCE
#define _GNU_SOURCE /* glibc: EAI_NODATA / EAI_ADDRFAMILY, as the packages' glue sees them */
#endif
#ifdef _WIN32
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <winsock2.h>
#include <ws2tcpip.h> /* EAI_* (macros only: nothing is linked) */
#endif
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#include "pion_ioerr.h"

int32_t pion_ioerr_test_from_errno(int32_t e) {
    return pion_ioerr_kind_from_errno((int)e);
}

int32_t pion_ioerr_test_from_win32(int64_t e) {
    return pion_ioerr_kind_from_win32((uint32_t)e);
}

/* Fills `rec` (cap bytes) like a package's glue does. */
void pion_ioerr_test_fill(char *rec, int32_t cap, int32_t kind, int64_t code, const char *msg) {
    pion_ioerr_set(rec, cap, kind, code, msg);
}

#define NAMED(x) {#x, x}
static const struct {
    const char *name;
    int value;
} errno_names[] = {
#ifdef ENOENT
    NAMED(ENOENT),
#endif
#ifdef EACCES
    NAMED(EACCES),
#endif
#ifdef EPERM
    NAMED(EPERM),
#endif
#ifdef EEXIST
    NAMED(EEXIST),
#endif
#ifdef ENOTDIR
    NAMED(ENOTDIR),
#endif
#ifdef EISDIR
    NAMED(EISDIR),
#endif
#ifdef ENOTEMPTY
    NAMED(ENOTEMPTY),
#endif
#ifdef EINVAL
    NAMED(EINVAL),
#endif
#ifdef ETIMEDOUT
    NAMED(ETIMEDOUT),
#endif
#ifdef EINTR
    NAMED(EINTR),
#endif
#ifdef EPIPE
    NAMED(EPIPE),
#endif
#ifdef EAGAIN
    NAMED(EAGAIN),
#endif
#ifdef EWOULDBLOCK
    NAMED(EWOULDBLOCK),
#endif
#ifdef ENOSPC
    NAMED(ENOSPC),
#endif
#ifdef EDQUOT
    NAMED(EDQUOT),
#endif
#ifdef EROFS
    NAMED(EROFS),
#endif
#ifdef EXDEV
    NAMED(EXDEV),
#endif
#ifdef ELOOP
    NAMED(ELOOP),
#endif
#ifdef EMLINK
    NAMED(EMLINK),
#endif
#ifdef EBUSY
    NAMED(EBUSY),
#endif
#ifdef ETXTBSY
    NAMED(ETXTBSY),
#endif
#ifdef ENOSYS
    NAMED(ENOSYS),
#endif
#ifdef ENOTSUP
    NAMED(ENOTSUP),
#endif
#ifdef EOPNOTSUPP
    NAMED(EOPNOTSUPP),
#endif
#ifdef ECONNREFUSED
    NAMED(ECONNREFUSED),
#endif
#ifdef ECONNRESET
    NAMED(ECONNRESET),
#endif
#ifdef ECONNABORTED
    NAMED(ECONNABORTED),
#endif
#ifdef ENOTCONN
    NAMED(ENOTCONN),
#endif
#ifdef EADDRINUSE
    NAMED(EADDRINUSE),
#endif
#ifdef EADDRNOTAVAIL
    NAMED(EADDRNOTAVAIL),
#endif
#ifdef ENETUNREACH
    NAMED(ENETUNREACH),
#endif
#ifdef ENETDOWN
    NAMED(ENETDOWN),
#endif
#ifdef EHOSTUNREACH
    NAMED(EHOSTUNREACH),
#endif
#ifdef ENAMETOOLONG
    NAMED(ENAMETOOLONG),
#endif
#ifdef EILSEQ
    NAMED(EILSEQ),
#endif
#ifdef ESHUTDOWN
    NAMED(ESHUTDOWN),
#endif
#ifdef EFBIG
    NAMED(EFBIG),
#endif
#ifdef ENOMEM
    NAMED(ENOMEM),
#endif
#ifdef EBADF
    NAMED(EBADF),
#endif
#ifdef EAFNOSUPPORT
    NAMED(EAFNOSUPPORT),
#endif
#ifdef ENOTTY
    NAMED(ENOTTY),
#endif
#ifdef EPROTONOSUPPORT
    NAMED(EPROTONOSUPPORT),
#endif
#ifdef ESOCKTNOSUPPORT
    NAMED(ESOCKTNOSUPPORT),
#endif
#ifdef EIO
    NAMED(EIO),
#endif
#ifdef ENOEXEC
    NAMED(ENOEXEC),
#endif
#ifdef ESRCH
    NAMED(ESRCH),
#endif
};

/* This platform's value of the errno constant `name`, or -1 when its libc
 * does not define it. */
int32_t pion_ioerr_test_errno_value(const char *name) {
    for (size_t i = 0; i < sizeof(errno_names) / sizeof(errno_names[0]); i++) {
        if (strcmp(errno_names[i].name, name) == 0) return errno_names[i].value;
    }
    return -1;
}

/* One greppable stderr line (kept in CI logs) for a skipped table row. */
int32_t pion_ioerr_test_note(const char *line) {
    fprintf(stderr, "%s\n", line);
    fflush(stderr);
    return 0;
}

int32_t pion_ioerr_test_from_gai(int32_t gai, int32_t sys_errno) {
    return pion_ioerr_kind_from_gai((int)gai, (int)sys_errno);
}

#define GAI(x) {#x, x}
static const struct {
    const char *name;
    int value;
} gai_names[] = {
#ifdef EAI_NONAME
    GAI(EAI_NONAME),
#endif
#ifdef EAI_NODATA
    GAI(EAI_NODATA),
#endif
#ifdef EAI_ADDRFAMILY
    GAI(EAI_ADDRFAMILY),
#endif
#ifdef EAI_AGAIN
    GAI(EAI_AGAIN),
#endif
#ifdef EAI_MEMORY
    GAI(EAI_MEMORY),
#endif
#ifdef EAI_FAMILY
    GAI(EAI_FAMILY),
#endif
#ifdef EAI_SOCKTYPE
    GAI(EAI_SOCKTYPE),
#endif
#ifdef EAI_SERVICE
    GAI(EAI_SERVICE),
#endif
#ifdef EAI_BADFLAGS
    GAI(EAI_BADFLAGS),
#endif
#ifdef EAI_FAIL
    GAI(EAI_FAIL),
#endif
#ifdef EAI_SYSTEM
    GAI(EAI_SYSTEM),
#endif
};

/* This platform's value of the getaddrinfo constant `name`, or 0 when it is
 * not defined here (0 is never an EAI_* error). */
int32_t pion_ioerr_test_gai_value(const char *name) {
    for (size_t i = 0; i < sizeof(gai_names) / sizeof(gai_names[0]); i++) {
        if (strcmp(gai_names[i].name, name) == 0) return gai_names[i].value;
    }
    return 0;
}
