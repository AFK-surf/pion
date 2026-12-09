/* std/ioerr C side: the error record a package's C glue fills and the
 * errno / Windows error code -> `ErrorKind` mapping. Header only (every
 * function is `static inline`), so `std/ioerr` itself compiles to no object
 * file; a package's glue does `#include "pion_ioerr.h"` with
 * `cc_flags = ["-I../ioerr/csrc"]` in its `pion.toml`.
 *
 * Error record (allocated by `ioerr::record_new()`, `PION_IOERR_RECORD_CAP`
 * bytes, read back by `ioerr::record_take`):
 *   [0, 8)    int64 kind  (`PION_IOERR_*`, the `ErrorKind` declaration order)
 *   [8, 16)   int64 code  (raw `errno` / `GetLastError()`, 0 when none)
 *   [16, cap) NUL-terminated UTF-8 message
 *
 * The Windows table uses numeric literals (no <windows.h>), so it compiles
 * and is unit-tested on every host. */
#ifndef PION_IOERR_H
#define PION_IOERR_H

#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

/* Kinds: must match `ErrorKind` in std/ioerr/ioerr.pion (declaration order). */
#define PION_IOERR_OTHER 0
#define PION_IOERR_NOT_FOUND 1
#define PION_IOERR_PERMISSION_DENIED 2
#define PION_IOERR_ALREADY_EXISTS 3
#define PION_IOERR_NOT_A_DIRECTORY 4
#define PION_IOERR_IS_A_DIRECTORY 5
#define PION_IOERR_DIRECTORY_NOT_EMPTY 6
#define PION_IOERR_INVALID_INPUT 7
#define PION_IOERR_TIMED_OUT 8
#define PION_IOERR_INTERRUPTED 9
#define PION_IOERR_BROKEN_PIPE 10
#define PION_IOERR_WOULD_BLOCK 11
#define PION_IOERR_UNEXPECTED_EOF 12
#define PION_IOERR_STORAGE_FULL 13
#define PION_IOERR_READ_ONLY_FILESYSTEM 14
#define PION_IOERR_CROSSES_DEVICES 15
#define PION_IOERR_TOO_MANY_LINKS 16
#define PION_IOERR_RESOURCE_BUSY 17
#define PION_IOERR_UNSUPPORTED 18
#define PION_IOERR_CONNECTION_REFUSED 19
#define PION_IOERR_CONNECTION_RESET 20
#define PION_IOERR_CONNECTION_ABORTED 21
#define PION_IOERR_NOT_CONNECTED 22
#define PION_IOERR_ADDR_IN_USE 23
#define PION_IOERR_ADDR_NOT_AVAILABLE 24
#define PION_IOERR_NETWORK_UNREACHABLE 25
#define PION_IOERR_HOST_UNREACHABLE 26
#define PION_IOERR_INVALID_FILENAME 27
#define PION_IOERR_FILE_TOO_LARGE 28
#define PION_IOERR_OUT_OF_MEMORY 29
#define PION_IOERR_INVALID_DATA 30

#define PION_IOERR_HDR 16
#define PION_IOERR_MSG_CAP 512
#define PION_IOERR_RECORD_CAP (PION_IOERR_HDR + PION_IOERR_MSG_CAP)

/* POSIX `errno` (also the C runtime's `errno` on Windows) -> kind. Each case
 * is guarded: a constant this libc lacks is simply not mapped. */
static inline int32_t pion_ioerr_kind_from_errno(int e) {
    if (e == 0) return PION_IOERR_OTHER;
#ifdef ENOENT
    if (e == ENOENT) return PION_IOERR_NOT_FOUND;
#endif
#ifdef EACCES
    if (e == EACCES) return PION_IOERR_PERMISSION_DENIED;
#endif
#ifdef EPERM
    if (e == EPERM) return PION_IOERR_PERMISSION_DENIED;
#endif
#ifdef EEXIST
    if (e == EEXIST) return PION_IOERR_ALREADY_EXISTS;
#endif
#ifdef ENOTDIR
    if (e == ENOTDIR) return PION_IOERR_NOT_A_DIRECTORY;
#endif
#ifdef EISDIR
    if (e == EISDIR) return PION_IOERR_IS_A_DIRECTORY;
#endif
#ifdef ENOTEMPTY
    if (e == ENOTEMPTY) return PION_IOERR_DIRECTORY_NOT_EMPTY;
#endif
#ifdef EINVAL
    if (e == EINVAL) return PION_IOERR_INVALID_INPUT;
#endif
#ifdef ETIMEDOUT
    if (e == ETIMEDOUT) return PION_IOERR_TIMED_OUT;
#endif
#ifdef EINTR
    if (e == EINTR) return PION_IOERR_INTERRUPTED;
#endif
#ifdef EPIPE
    if (e == EPIPE) return PION_IOERR_BROKEN_PIPE;
#endif
#ifdef EAGAIN
    if (e == EAGAIN) return PION_IOERR_WOULD_BLOCK;
#endif
#ifdef EWOULDBLOCK
    if (e == EWOULDBLOCK) return PION_IOERR_WOULD_BLOCK;
#endif
#ifdef ENOSPC
    if (e == ENOSPC) return PION_IOERR_STORAGE_FULL;
#endif
#ifdef EDQUOT
    if (e == EDQUOT) return PION_IOERR_STORAGE_FULL;
#endif
#ifdef EROFS
    if (e == EROFS) return PION_IOERR_READ_ONLY_FILESYSTEM;
#endif
#ifdef EXDEV
    if (e == EXDEV) return PION_IOERR_CROSSES_DEVICES;
#endif
#ifdef ELOOP
    if (e == ELOOP) return PION_IOERR_TOO_MANY_LINKS;
#endif
#ifdef EMLINK
    if (e == EMLINK) return PION_IOERR_TOO_MANY_LINKS;
#endif
#ifdef EBUSY
    if (e == EBUSY) return PION_IOERR_RESOURCE_BUSY;
#endif
#ifdef ETXTBSY
    if (e == ETXTBSY) return PION_IOERR_RESOURCE_BUSY;
#endif
#ifdef ENOSYS
    if (e == ENOSYS) return PION_IOERR_UNSUPPORTED;
#endif
#ifdef ENOTSUP
    if (e == ENOTSUP) return PION_IOERR_UNSUPPORTED;
#endif
#ifdef EOPNOTSUPP
    if (e == EOPNOTSUPP) return PION_IOERR_UNSUPPORTED;
#endif
#ifdef ECONNREFUSED
    if (e == ECONNREFUSED) return PION_IOERR_CONNECTION_REFUSED;
#endif
#ifdef ECONNRESET
    if (e == ECONNRESET) return PION_IOERR_CONNECTION_RESET;
#endif
#ifdef ECONNABORTED
    if (e == ECONNABORTED) return PION_IOERR_CONNECTION_ABORTED;
#endif
#ifdef ENOTCONN
    if (e == ENOTCONN) return PION_IOERR_NOT_CONNECTED;
#endif
#ifdef EADDRINUSE
    if (e == EADDRINUSE) return PION_IOERR_ADDR_IN_USE;
#endif
#ifdef EADDRNOTAVAIL
    if (e == EADDRNOTAVAIL) return PION_IOERR_ADDR_NOT_AVAILABLE;
#endif
#ifdef ENETUNREACH
    if (e == ENETUNREACH) return PION_IOERR_NETWORK_UNREACHABLE;
#endif
#ifdef ENETDOWN
    if (e == ENETDOWN) return PION_IOERR_NETWORK_UNREACHABLE;
#endif
#ifdef EHOSTUNREACH
    if (e == EHOSTUNREACH) return PION_IOERR_HOST_UNREACHABLE;
#endif
#ifdef ENAMETOOLONG
    if (e == ENAMETOOLONG) return PION_IOERR_INVALID_FILENAME;
#endif
#ifdef EFBIG
    if (e == EFBIG) return PION_IOERR_FILE_TOO_LARGE;
#endif
#ifdef ENOMEM
    if (e == ENOMEM) return PION_IOERR_OUT_OF_MEMORY;
#endif
    return PION_IOERR_OTHER;
}

/* Windows `GetLastError()` / `WSAGetLastError()` -> kind. */
static inline int32_t pion_ioerr_kind_from_win32(uint32_t e) {
    switch (e) {
    case 2:     /* ERROR_FILE_NOT_FOUND */
    case 3:     /* ERROR_PATH_NOT_FOUND */
    case 15:    /* ERROR_INVALID_DRIVE */
    case 53:    /* ERROR_BAD_NETPATH */
    case 67:    /* ERROR_BAD_NET_NAME */
        return PION_IOERR_NOT_FOUND;
    case 5:     /* ERROR_ACCESS_DENIED */
    case 1314:  /* ERROR_PRIVILEGE_NOT_HELD */
    case 10013: /* WSAEACCES */
        return PION_IOERR_PERMISSION_DENIED;
    case 80:    /* ERROR_FILE_EXISTS */
    case 183:   /* ERROR_ALREADY_EXISTS */
        return PION_IOERR_ALREADY_EXISTS;
    case 267:   /* ERROR_DIRECTORY (the directory name is invalid) */
        return PION_IOERR_NOT_A_DIRECTORY;
    case 145:   /* ERROR_DIR_NOT_EMPTY */
        return PION_IOERR_DIRECTORY_NOT_EMPTY;
    case 87:    /* ERROR_INVALID_PARAMETER */
    case 131:   /* ERROR_NEGATIVE_SEEK */
    case 10022: /* WSAEINVAL */
        return PION_IOERR_INVALID_INPUT;
    case 258:   /* WAIT_TIMEOUT */
    case 1460:  /* ERROR_TIMEOUT */
    case 10060: /* WSAETIMEDOUT */
        return PION_IOERR_TIMED_OUT;
    case 995:   /* ERROR_OPERATION_ABORTED */
    case 10004: /* WSAEINTR */
        return PION_IOERR_INTERRUPTED;
    case 109:   /* ERROR_BROKEN_PIPE */
    case 232:   /* ERROR_NO_DATA (the pipe is being closed) */
        return PION_IOERR_BROKEN_PIPE;
    case 10035: /* WSAEWOULDBLOCK */
        return PION_IOERR_WOULD_BLOCK;
    case 38:    /* ERROR_HANDLE_EOF */
        return PION_IOERR_UNEXPECTED_EOF;
    case 39:    /* ERROR_HANDLE_DISK_FULL */
    case 112:   /* ERROR_DISK_FULL */
    case 1295:  /* ERROR_DISK_QUOTA_EXCEEDED */
        return PION_IOERR_STORAGE_FULL;
    case 19:    /* ERROR_WRITE_PROTECT */
        return PION_IOERR_READ_ONLY_FILESYSTEM;
    case 17:    /* ERROR_NOT_SAME_DEVICE */
        return PION_IOERR_CROSSES_DEVICES;
    case 1142:  /* ERROR_TOO_MANY_LINKS */
    case 1921:  /* ERROR_CANT_RESOLVE_FILENAME (symbolic link loop) */
        return PION_IOERR_TOO_MANY_LINKS;
    case 32:    /* ERROR_SHARING_VIOLATION */
    case 33:    /* ERROR_LOCK_VIOLATION */
    case 142:   /* ERROR_BUSY_DRIVE */
    case 170:   /* ERROR_BUSY */
        return PION_IOERR_RESOURCE_BUSY;
    case 1:     /* ERROR_INVALID_FUNCTION */
    case 50:    /* ERROR_NOT_SUPPORTED */
    case 120:   /* ERROR_CALL_NOT_IMPLEMENTED */
    case 10045: /* WSAEOPNOTSUPP */
        return PION_IOERR_UNSUPPORTED;
    case 1225:  /* ERROR_CONNECTION_REFUSED */
    case 10061: /* WSAECONNREFUSED */
        return PION_IOERR_CONNECTION_REFUSED;
    case 64:    /* ERROR_NETNAME_DELETED */
    case 10054: /* WSAECONNRESET */
        return PION_IOERR_CONNECTION_RESET;
    case 1236:  /* ERROR_CONNECTION_ABORTED */
    case 10053: /* WSAECONNABORTED */
        return PION_IOERR_CONNECTION_ABORTED;
    case 10057: /* WSAENOTCONN */
        return PION_IOERR_NOT_CONNECTED;
    case 10048: /* WSAEADDRINUSE */
        return PION_IOERR_ADDR_IN_USE;
    case 10049: /* WSAEADDRNOTAVAIL */
        return PION_IOERR_ADDR_NOT_AVAILABLE;
    case 1231:  /* ERROR_NETWORK_UNREACHABLE */
    case 10050: /* WSAENETDOWN */
    case 10051: /* WSAENETUNREACH */
        return PION_IOERR_NETWORK_UNREACHABLE;
    case 1232:  /* ERROR_HOST_UNREACHABLE */
    case 10065: /* WSAEHOSTUNREACH */
        return PION_IOERR_HOST_UNREACHABLE;
    case 123:   /* ERROR_INVALID_NAME */
    case 206:   /* ERROR_FILENAME_EXCED_RANGE */
        return PION_IOERR_INVALID_FILENAME;
    case 223:   /* ERROR_FILE_TOO_LARGE */
        return PION_IOERR_FILE_TOO_LARGE;
    case 8:     /* ERROR_NOT_ENOUGH_MEMORY */
    case 14:    /* ERROR_OUTOFMEMORY */
        return PION_IOERR_OUT_OF_MEMORY;
    default:
        return PION_IOERR_OTHER;
    }
}

/* Writes the kind and code of the record; returns the message area (NULL for
 * a NULL record). `cap` is the record's whole capacity. */
static inline char *pion_ioerr_tag(char *rec, int32_t cap, int32_t kind, int64_t code) {
    if (!rec || cap <= PION_IOERR_HDR) return NULL;
    int64_t k = kind;
    memcpy(rec, &k, 8); /* memcpy: the record need not be aligned */
    memcpy(rec + 8, &code, 8);
    return rec + PION_IOERR_HDR;
}

/* Fills a record with a kind, a raw code and a message. */
static inline void pion_ioerr_set(char *rec, int32_t cap, int32_t kind, int64_t code, const char *msg) {
    char *m = pion_ioerr_tag(rec, cap, kind, code);
    if (!m) return;
    snprintf(m, (size_t)(cap - PION_IOERR_HDR), "%s", msg ? msg : "unknown error");
}

#endif
