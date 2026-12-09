/* std/ioerr test-only entries, linked only by `pionc test std/ioerr`
 * (`[link.test]`): feed raw error numbers to the header's mapping and look up
 * this platform's value of an errno constant by name. */
#include <stdint.h>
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
#ifdef EFBIG
    NAMED(EFBIG),
#endif
#ifdef ENOMEM
    NAMED(ENOMEM),
#endif
#ifdef EBADF
    NAMED(EBADF),
#endif
#ifdef EIO
    NAMED(EIO),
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
