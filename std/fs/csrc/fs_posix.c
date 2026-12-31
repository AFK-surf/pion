/* std/fs POSIX (macOS, iOS, Linux, Android) glue: streaming file handles,
 * structured metadata, directories, TOCTOU-safe recursive removal, file
 * copy, temporary names, path canonicalization and advisory file locks.
 * Linked only into programs that import `fs` (`[link.<os>] c_sources`).
 *
 * Conventions shared with std/os: paths arrive as `(ptr, len)` and are
 * refused when empty or holding an embedded NUL, and every descriptor is
 * opened close-on-exec. Every fallible call fills `err_buf`, an std/ioerr
 * error record (`pion_ioerr.h`): the `ErrorKind` (mapped from `errno`), the
 * raw `errno` and a UTF-8 message (`<context>: <strerror>`). */
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#ifndef _FILE_OFFSET_BITS
#define _FILE_OFFSET_BITS 64
#endif
#ifdef __APPLE__
#ifndef _DARWIN_C_SOURCE
#define _DARWIN_C_SOURCE
#endif
#endif

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>

#include "pion_ioerr.h"
#include "fs_scratch.h"
#include "fs_list.h"
#include "fs_lock_range.h"
#include "fs_shared_map.h"

#ifdef __APPLE__
#include <copyfile.h>
#include <sys/clonefile.h>
#include <TargetConditionals.h>
#include <sys/xattr.h>
#if !defined(TARGET_OS_IPHONE) || !TARGET_OS_IPHONE
#include <sys/acl.h>
#endif
#include <sys/mount.h>
#endif
#ifdef __linux__
#include <sys/syscall.h>
#include <sys/ioctl.h>
#include <sys/xattr.h>
#ifndef FICLONE
#define FICLONE _IOW(0x94, 9, int)
#endif
#endif

/* Open flags (mirrors `fs.pion`). */
#define FS_O_READ 1
#define FS_O_WRITE 2
#define FS_O_APPEND 4
#define FS_O_TRUNC 8
#define FS_O_CREATE 16
#define FS_O_CREATE_NEW 32
#define FS_O_NOFOLLOW 64
#define FS_O_NONBLOCK 128

/* Kinds (mirrors `FileKind` order). */
#define FS_K_FILE 0
#define FS_K_DIR 1
#define FS_K_LINK 2
#define FS_K_OTHER 3

/* `pion_fs_std_stat` modes and its answer for a missing path (mirrors `fs.pion`). */
#define FS_STAT_FOLLOW 1
#define FS_STAT_TRY 2
#define FS_STAT_MISSING 2
/* Added to the `kind` of `pion_fs_dir_stat`, with the same answer. */
#define FS_DIR_STAT_TRY 4

/* An error that did not come from the OS (code 0), of kind `kind`. */
static void set_err(char *buf, int32_t cap, int32_t kind, const char *msg) {
    pion_ioerr_set(buf, cap, kind, 0, msg);
}

/* Appends `s` at `m + at`, cut to what fits before the terminator of an
 * `n`-byte buffer (as `snprintf` cuts); returns the new length. */
static size_t put_text(char *m, size_t n, size_t at, const char *s) {
    size_t l = strlen(s);
    if (l > n - 1 - at) l = n - 1 - at;
    memcpy(m + at, s, l);
    m[at + l] = '\0';
    return at + l;
}

/* `<ctx>: <strerror(err)>` of kind `kind` with code `err`. */
static void set_errno_err_kind(char *buf, int32_t cap, int32_t kind, const char *ctx, int err) {
    char *m = pion_ioerr_tag(buf, cap, kind, err);
    if (!m) return;
    size_t n = (size_t)(cap - PION_IOERR_HDR);
    size_t at = put_text(m, n, put_text(m, n, 0, ctx), ": ");
    put_text(m, n, at, strerror(err));
}

/* `<ctx>: <strerror(err)>`, the kind mapped from `err`. */
static void set_errno_err(char *buf, int32_t cap, const char *ctx, int err) {
    set_errno_err_kind(buf, cap, pion_ioerr_kind_from_errno(err), ctx, err);
}

/* `s` holds exactly `len` bytes with no embedded NUL and is non-empty. */
static int check_path(const char *s, int32_t len, char *err_buf, int32_t err_cap) {
    if (!s || len <= 0 || strlen(s) != (size_t)len) {
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, "path must be non-empty and NUL-free");
        return 0;
    }
    return 1;
}

int32_t pion_fs_std_is_windows(void) {
    return 0;
}

/* ---- file handles ------------------------------------------------------ */

/* Handle >= 0, -1 on error, -2 when `FS_O_CREATE_NEW` found an existing entry. */
int64_t pion_fs_dir_file(int64_t, const char *, int32_t, int32_t, char *, int32_t);

int64_t pion_fs_std_open(const char *path, int32_t len, int32_t flags, int32_t mode,
                         char *err_buf, int32_t err_cap) {
    if (!check_path(path, len, err_buf, err_cap)) return -1;
    return pion_fs_dir_file(AT_FDCWD, path, flags, mode, err_buf, err_cap);
}

int64_t pion_fs_dir_file(int64_t h, const char *path, int32_t flags, int32_t mode,
                         char *err_buf, int32_t err_cap) {
    int rd = (flags & FS_O_READ) != 0;
    int wr = (flags & (FS_O_WRITE | FS_O_APPEND)) != 0;
    int of = O_CLOEXEC;
    if (rd && wr) of |= O_RDWR;
    else if (wr) of |= O_WRONLY;
    else of |= O_RDONLY;
    if (flags & FS_O_NOFOLLOW) of |= O_NOFOLLOW;
    if (flags & FS_O_NONBLOCK) of |= O_NONBLOCK;
    if (flags & FS_O_APPEND) of |= O_APPEND;
    if (flags & FS_O_TRUNC) of |= O_TRUNC;
    if (flags & FS_O_CREATE_NEW) of |= O_CREAT | O_EXCL;
    else if (flags & FS_O_CREATE) of |= O_CREAT;
    int fd;
    do {
        fd = openat((int)h, path, of, (mode_t)(mode & 07777));
    } while (fd < 0 && errno == EINTR);
    if (fd < 0) {
        int e = errno;
        set_errno_err(err_buf, err_cap, "open failed", e);
        return ((flags & FS_O_CREATE_NEW) && e == EEXIST) ? -2 : -1;
    }
    return (int64_t)fd;
}

/* Bytes read (> 0), 0 at EOF, -1 on error. */
int32_t pion_fs_std_read(int64_t h, void *buf, int32_t max_bytes, char *err_buf, int32_t err_cap) {
    if (h < 0) {
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, "read: file is closed");
        return -1;
    }
    ssize_t n;
    do {
        n = read((int)h, buf, (size_t)max_bytes);
    } while (n < 0 && errno == EINTR);
    if (n < 0) {
        set_errno_err(err_buf, err_cap, "read failed", errno);
        return -1;
    }
    return (int32_t)n;
}

int32_t pion_fs_std_io_at(int64_t h, int64_t offset, void *buf, int32_t len, int32_t writing,
                           char *err_buf, int32_t err_cap) {
    ssize_t n;
    do {
        n = writing ? pwrite((int)h, buf, (size_t)len, (off_t)offset)
                    : pread((int)h, buf, (size_t)len, (off_t)offset);
    } while (n < 0 && errno == EINTR);
    if (n < 0) set_errno_err(err_buf, err_cap, writing ? "pwrite failed" : "pread failed", errno);
    return (int32_t)n;
}

/* Writes all `len` bytes: 0, or -1 (a short write that cannot progress is an error). */
int32_t pion_fs_std_write_all(int64_t h, const void *buf, int64_t len, char *err_buf, int32_t err_cap) {
    if (h < 0) {
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, "write: file is closed");
        return -1;
    }
    const char *p = (const char *)buf;
    int64_t done = 0;
    while (done < len) {
        size_t chunk = (size_t)(len - done);
        if (chunk > (size_t)1 << 30) chunk = (size_t)1 << 30;
        ssize_t n = write((int)h, p + done, chunk);
        if (n < 0) {
            if (errno == EINTR) continue;
            set_errno_err(err_buf, err_cap, "write failed", errno);
            return -1;
        }
        if (n == 0) {
            set_err(err_buf, err_cap, PION_IOERR_OTHER, "write failed: wrote 0 bytes");
            return -1;
        }
        done += (int64_t)n;
    }
    return 0;
}

/* New absolute offset, or -1. `whence`: 0 start, 1 current, 2 end. */
int64_t pion_fs_std_seek(int64_t h, int64_t off, int32_t whence, char *err_buf, int32_t err_cap) {
    if (h < 0) {
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, "seek: file is closed");
        return -1;
    }
    int wh = whence == 0 ? SEEK_SET : (whence == 1 ? SEEK_CUR : SEEK_END);
    off_t r = lseek((int)h, (off_t)off, wh);
    if (r < 0) {
        set_errno_err(err_buf, err_cap, "seek failed", errno);
        return -1;
    }
    return (int64_t)r;
}

int32_t pion_fs_std_sync(int64_t h, char *err_buf, int32_t err_cap) {
    if (h < 0) {
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, "sync: file is closed");
        return -1;
    }
    int rc;
    do {
        rc = fsync((int)h);
    } while (rc != 0 && errno == EINTR);
    if (rc != 0) {
        set_errno_err(err_buf, err_cap, "fsync failed", errno);
        return -1;
    }
    return 0;
}

int32_t pion_fs_std_sync_full(int64_t h, char *err_buf, int32_t err_cap) {
#ifdef __APPLE__
    if (h < 0) {
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, "sync_full: file is closed");
        return -1;
    }
    int rc;
    do {
        rc = fcntl((int)h, F_FULLFSYNC, 0);
    } while (rc != 0 && errno == EINTR);
    if (rc == 0) return 0;
    int e = errno;
    if (e != ENOTSUP && e != EINVAL && e != ENODEV && e != ENOTTY) {
        set_errno_err(err_buf, err_cap, "fcntl(F_FULLFSYNC) failed", e);
        return -1;
    }
#endif
    return pion_fs_std_sync(h, err_buf, err_cap);
}

int32_t pion_fs_std_fchmod(int64_t h, int32_t mode, char *err_buf, int32_t err_cap) {
    if (h < 0) {
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, "file_set_permissions: file is closed");
        return -1;
    }
    int rc;
    do {
        rc = fchmod((int)h, (mode_t)(mode & 07777));
    } while (rc != 0 && errno == EINTR);
    if (rc != 0) set_errno_err(err_buf, err_cap, "fchmod failed", errno);
    return rc;
}

int32_t pion_fs_std_sync_dir(const char *path, int32_t len, char *err_buf, int32_t err_cap) {
    if (!check_path(path, len, err_buf, err_cap)) return -1;
    int fd;
    do {
        fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    } while (fd < 0 && errno == EINTR);
    if (fd < 0) {
        set_errno_err(err_buf, err_cap, "open directory failed", errno);
        return -1;
    }
    int rc = pion_fs_std_sync(fd, err_buf, err_cap);
    if (close(fd) != 0 && errno != EINTR && rc == 0) {
        set_errno_err(err_buf, err_cap, "close directory failed", errno);
        return -1;
    }
    return rc;
}

int32_t pion_fs_std_close(int64_t h, int32_t ranges, char *err_buf, int32_t err_cap) {
    (void)ranges;
    if (h < 0) return 0;
    /* POSIX leaves the descriptor state unspecified after EINTR; Linux and
     * macOS always release it, so never retry (a retry could close a
     * descriptor another thread just opened). */
    if (close((int)h) != 0 && errno != EINTR) {
        set_errno_err(err_buf, err_cap, "close failed", errno);
        return -1;
    }
    return 0;
}

/* Truncates or extends the file to `size` bytes. */
int32_t pion_fs_std_set_len(int64_t h, int64_t size, char *err_buf, int32_t err_cap) {
    if (h < 0) {
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, "set_len: file is closed");
        return -1;
    }
    int rc;
    do {
        rc = ftruncate((int)h, (off_t)size);
    } while (rc != 0 && errno == EINTR);
    if (rc != 0) {
        set_errno_err(err_buf, err_cap, "ftruncate failed", errno);
        return -1;
    }
    return 0;
}

/* ---- metadata ---------------------------------------------------------- */

/* Overflow-safe conversion of `(tv_sec, tv_nsec)` to Unix epoch milliseconds,
 * saturated to `[INT64_MIN, INT64_MAX]`. */
static int64_t timespec_to_ms_sat(time_t tv_sec, long tv_nsec) {
    int64_t sec = (int64_t)tv_sec;
    int64_t ms_part = (int64_t)(tv_nsec / 1000000L);
    if (sec > INT64_MAX / 1000) return INT64_MAX;
    if (sec < INT64_MIN / 1000) {
        if (sec == (INT64_MIN / 1000) - 1) {
            int64_t base = (INT64_MIN / 1000) * 1000;
            int64_t adj = ms_part - 1000;
            if (adj < INT64_MIN - base) return INT64_MIN;
            return base + adj;
        }
        return INT64_MIN;
    }
    int64_t prod = sec * 1000;
    if (ms_part > 0 && prod > INT64_MAX - ms_part) return INT64_MAX;
    if (ms_part < 0 && prod < INT64_MIN - ms_part) return INT64_MIN;
    return prod + ms_part;
}

/* Sixteen int64 slots, in the order read by meta_from. */
static void fill_meta(const struct stat *st, int64_t *out) {
    int k = FS_K_OTHER;
    if (S_ISREG(st->st_mode)) k = FS_K_FILE;
    else if (S_ISDIR(st->st_mode)) k = FS_K_DIR;
    else if (S_ISLNK(st->st_mode)) k = FS_K_LINK;
    out[0] = k;
    out[1] = (int64_t)st->st_size;
    out[2] = (int64_t)(st->st_mode & 07777);
#ifdef __APPLE__
    struct timespec mt = st->st_mtimespec, ct = st->st_ctimespec, at = st->st_atimespec;
#else
    struct timespec mt = st->st_mtim, ct = st->st_ctim, at = st->st_atim;
#endif
    out[3] = timespec_to_ms_sat(mt.tv_sec, mt.tv_nsec);
    out[4] = (int64_t)st->st_dev;
    out[5] = (int64_t)st->st_ino;
    out[6] = (int64_t)st->st_nlink;
    out[7] = (int32_t)st->st_uid;
    out[8] = (int32_t)st->st_mode;
    out[9] = mt.tv_nsec;
    out[10] = timespec_to_ms_sat(ct.tv_sec, ct.tv_nsec);
    out[11] = ct.tv_nsec;
    out[12] = timespec_to_ms_sat(at.tv_sec, at.tv_nsec);
    out[13] = at.tv_nsec;
    out[14] = 0;
    out[15] = k == FS_K_DIR;
}

/* `mode`: FS_STAT_FOLLOW follows a final link; FS_STAT_TRY makes a missing
 * path (kind NotFound) an answer, FS_STAT_MISSING, with no error written.
 * `out` may be NULL. 0 ok, 1 path does not exist (ENOENT / ENOTDIR) with the
 * error written, -1 other error. */
int32_t pion_fs_std_stat(const char *path, int32_t len, int32_t mode, int64_t *out,
                         char *err_buf, int32_t err_cap) {
    if (!check_path(path, len, err_buf, err_cap)) return -1;
    struct stat st;
    int follow = mode & FS_STAT_FOLLOW;
    int rc = follow ? stat(path, &st) : lstat(path, &st);
    if (rc != 0) {
        int e = errno;
        if ((mode & FS_STAT_TRY) && e == ENOENT) return FS_STAT_MISSING;
        set_errno_err(err_buf, err_cap, follow ? "stat failed" : "lstat failed", e);
        return (e == ENOENT || e == ENOTDIR) ? 1 : -1;
    }
    if (out) fill_meta(&st, out);
    return 0;
}

int32_t pion_fs_std_fstat(int64_t h, int64_t *out, char *err_buf, int32_t err_cap) {
    if (h < 0) {
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, "metadata: file is closed");
        return -1;
    }
    struct stat st;
    if (fstat((int)h, &st) != 0) {
        set_errno_err(err_buf, err_cap, "fstat failed", errno);
        return -1;
    }
    fill_meta(&st, out);
    return 0;
}

/* ---- directories ------------------------------------------------------- */

/* 0 created, 1 something already exists at `path`, -1 other failure
 * (the `pion_fs_mkdir_excl_status` contract, with a caller-chosen mode). */
int32_t pion_fs_std_mkdir(const char *path, int32_t len, int32_t mode, char *err_buf, int32_t err_cap) {
    if (!check_path(path, len, err_buf, err_cap)) return -1;
    if (mkdir(path, (mode_t)(mode & 07777)) == 0) return 0;
    int e = errno;
    set_errno_err(err_buf, err_cap, "mkdir failed", e);
    return e == EEXIST ? 1 : -1;
}

/* 0 created, 1 directory already exists at `path`, -1 error (including
 * AlreadyExists when a non-directory occupies `path`, or InvalidInput when
 * `mode` is outside `0..0o7777`). */
int32_t pion_fs_std_mkdir_mode(const char *path, int32_t len, int32_t mode, char *err_buf, int32_t err_cap) {
    if (!check_path(path, len, err_buf, err_cap)) return -1;
    if (mode < 0 || mode > 07777) {
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, "mode must be within 0..0o7777");
        return -1;
    }
    if (mkdir(path, (mode_t)mode) == 0) return 0;
    int e = errno;
    if (e == EEXIST) {
        struct stat st;
        if (stat(path, &st) == 0 && S_ISDIR(st.st_mode)) return 1;
    }
    set_errno_err(err_buf, err_cap, "mkdir failed", e);
    return -1;
}

/* Converts Unix epoch milliseconds to `struct timespec` with floor division
 * so `tv_nsec` is always in `[0, 999_999_999]`, even for negative timestamps.
 * Returns 0 if `sec` overflows `time_t`, 1 on success. */
static int ms_to_timespec(int64_t ms, struct timespec *ts) {
    int64_t sec = ms / 1000;
    int64_t rem = ms % 1000;
    if (rem < 0) {
        rem += 1000;
        sec -= 1;
    }
    time_t tsec = (time_t)sec;
    if ((int64_t)tsec != sec) return 0;
    ts->tv_sec = tsec;
    ts->tv_nsec = (long)(rem * 1000000LL);
    return 1;
}

int32_t pion_fs_std_hard_link(const char *src, int32_t slen, const char *dst, int32_t dlen,
                               char *err_buf, int32_t err_cap) {
    if (!check_path(src, slen, err_buf, err_cap) || !check_path(dst, dlen, err_buf, err_cap)) return -1;
    if (linkat(AT_FDCWD, src, AT_FDCWD, dst, 0) == 0) return 0;
    set_errno_err(err_buf, err_cap, "linkat failed", errno);
    return -1;
}

int32_t pion_fs_std_utimes_nofollow_now(const char *path, int32_t len, char *err_buf, int32_t err_cap) {
    if (!check_path(path, len, err_buf, err_cap)) return -1;
    int rc;
    do {
        rc = utimensat(AT_FDCWD, path, NULL, AT_SYMLINK_NOFOLLOW);
    } while (rc < 0 && errno == EINTR);
    if (rc < 0) set_errno_err(err_buf, err_cap, "utimensat failed", errno);
    return rc;
}

static int apply_times(int fd, const char *path, int flags, const struct timespec ts[2],
                       char *err_buf, int32_t err_cap) {
    int rc;
    do {
        rc = path ? utimensat(fd, path, ts, flags) : futimens(fd, ts);
    } while (rc != 0 && errno == EINTR);
    if (rc != 0) {
        set_errno_err(err_buf, err_cap, path ? "utimensat failed" : "futimens failed", errno);
        return -1;
    }
    return 0;
}

static int set_times_at(int fd, const char *path, int flags, int64_t atime_ms, int64_t mtime_ms,
                        char *err_buf, int32_t err_cap) {
    struct timespec ts[2];
    if (!ms_to_timespec(atime_ms, &ts[0]) || !ms_to_timespec(mtime_ms, &ts[1])) {
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, "set_times: timestamp out of range");
        return -1;
    }
    return apply_times(fd, path, flags, ts, err_buf, err_cap);
}

static int set_ns(int fd, const char *path, int flags, int64_t as, int32_t an, int64_t ms, int32_t mn,
                  char *err, int32_t cap) {
    struct timespec ts[2] = {{(time_t)as, an}, {(time_t)ms, mn}};
    if ((int64_t)ts[0].tv_sec != as || (int64_t)ts[1].tv_sec != ms ||
        (uint32_t)an >= 1000000000u || (uint32_t)mn >= 1000000000u) {
        set_err(err, cap, PION_IOERR_INVALID_INPUT, "set_times_ns: timestamp out of range");
        return -1;
    }
    return apply_times(fd, path, flags, ts, err, cap);
}

int32_t pion_fs_std_set_times_ns(const char *path, int32_t len, int32_t nofollow,
                                 int64_t as, int32_t an, int64_t ms, int32_t mn, char *err, int32_t cap) {
    if (!check_path(path, len, err, cap)) return -1;
    return set_ns(AT_FDCWD, path, nofollow ? AT_SYMLINK_NOFOLLOW : 0, as, an, ms, mn, err, cap);
}

int32_t pion_fs_file_set_times_ns(int64_t handle, int64_t as, int32_t an, int64_t ms, int32_t mn,
                                  char *err, int32_t cap) {
    if (handle < 0) {
        set_err(err, cap, PION_IOERR_INVALID_INPUT, "file_set_times_ns: closed file");
        return -1;
    }
    return set_ns((int)handle, NULL, 0, as, an, ms, mn, err, cap);
}

int32_t pion_fs_std_set_times(const char *path, int32_t len, int32_t nofollow, int64_t atime, int64_t mtime,
                              char *err, int32_t cap) {
    if (!check_path(path, len, err, cap)) return -1;
    return set_times_at(AT_FDCWD, path, nofollow ? AT_SYMLINK_NOFOLLOW : 0, atime, mtime, err, cap);
}

int32_t pion_fs_file_set_times(int64_t handle, int64_t atime, int64_t mtime, char *err, int32_t cap) {
    return set_times_at((int)handle, NULL, 0, atime, mtime, err, cap);
}

#if defined(__APPLE__) || defined(__linux__)
static int clone_error(char *err, int32_t cap, int code) {
    if (code == ENOTSUP || code == EOPNOTSUPP || code == EINVAL || code == ENOSYS
#ifdef __linux__
        || code == ENOTTY || code == EPERM
#endif
    ) {
        set_errno_err_kind(err, cap, PION_IOERR_UNSUPPORTED, "reflink", code);
    } else {
        set_errno_err(err, cap, "reflink", code);
    }
    return -1;
}
#endif

int32_t pion_fs_file_reflink(int64_t dst, int64_t src, char *err, int32_t cap) {
#ifdef __linux__
    int rc;
    do {
        rc = ioctl((int)dst, FICLONE, (int)src);
    } while (rc < 0 && errno == EINTR);
    return rc < 0 ? clone_error(err, cap, errno) : 0;
#else
    (void)dst;
    (void)src;
    set_err(err, cap, PION_IOERR_UNSUPPORTED, "unsupported: file_reflink");
    return -1;
#endif
}

#ifdef __linux__
static int clone_new(int src, int parent, const char *name, int access_mode, mode_t mode, char *err, int32_t cap) {
    int out;
    do {
        out = openat(parent, name, access_mode | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode);
    } while (out < 0 && errno == EINTR);
    if (out < 0) {
        set_errno_err(err, cap, "reflink: create", errno);
        return -1;
    }
    int rc = pion_fs_file_reflink(out, src, err, cap);
    if (rc == 0 && fchmod(out, mode) != 0) {
        set_errno_err(err, cap, "reflink: fchmod", errno);
        rc = -1;
    }
    if (close(out) != 0 && errno != EINTR && rc == 0) {
        set_errno_err(err, cap, "reflink: close", errno);
        rc = -1;
    }
    if (rc != 0) {
        while (unlinkat(parent, name, 0) != 0 && errno == EINTR) {}
    }
    return rc;
}
#endif

int32_t pion_fs_dir_reflink_file(int64_t src, int64_t parent, const char *name, char *err, int32_t cap) {
#if defined(__APPLE__) || defined(__linux__)
    struct stat st;
    if (fstat((int)src, &st) != 0) {
        set_errno_err(err, cap, "dir_reflink_file: fstat", errno);
        return -1;
    }
    if (!S_ISREG(st.st_mode)) {
        set_err(err, cap, S_ISDIR(st.st_mode) ? PION_IOERR_IS_A_DIRECTORY : PION_IOERR_INVALID_INPUT,
                "dir_reflink_file: expected a regular file");
        return -1;
    }
#ifdef __APPLE__
    if (fclonefileat((int)src, (int)parent, name, CLONE_NOFOLLOW) == 0) return 0;
    return clone_error(err, cap, errno);
#else
    return clone_new((int)src, (int)parent, name, O_RDWR, st.st_mode & 0777, err, cap);
#endif
#else
    (void)src;
    (void)parent;
    (void)name;
    set_err(err, cap, PION_IOERR_UNSUPPORTED, "unsupported: dir_reflink_file");
    return -1;
#endif
}

int32_t pion_fs_std_reflink(const char *src, int32_t slen, const char *dst, int32_t dlen, char *err, int32_t cap) {
    if (!check_path(src, slen, err, cap) || !check_path(dst, dlen, err, cap)) return -1;
#ifdef __APPLE__
    if (clonefile(src, dst, CLONE_NOFOLLOW) == 0) return 0;
    return clone_error(err, cap, errno);
#elif defined(__linux__)
    int in;
    do {
        in = open(src, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    } while (in < 0 && errno == EINTR);
    if (in < 0) {
        set_errno_err(err, cap, "reflink: open", errno);
        return -1;
    }
    struct stat st;
    int rc = -1;
    if (fstat(in, &st) != 0) {
        set_errno_err(err, cap, "reflink: fstat", errno);
    } else if (!S_ISREG(st.st_mode)) {
        set_err(err, cap, S_ISDIR(st.st_mode) ? PION_IOERR_UNSUPPORTED : PION_IOERR_INVALID_INPUT,
                "reflink: expected a regular file");
    } else {
        rc = clone_new(in, AT_FDCWD, dst, O_WRONLY, st.st_mode & 0777, err, cap);
    }
    close(in);
    return rc;
#else
    set_err(err, cap, PION_IOERR_UNSUPPORTED, "unsupported: reflink");
    return -1;
#endif
}

int32_t pion_fs_file_has_extra_metadata(int64_t handle, char *err, int32_t cap) {
#if defined(__APPLE__) || defined(__linux__)
    int fd = (int)handle;
    struct stat st;
    if (fstat(fd, &st) != 0) {
        set_errno_err(err, cap, "fstat", errno);
        return -1;
    }
    if (st.st_mode & 07000) return 1;
#ifdef __APPLE__
    if (st.st_flags) return 1;
    ssize_t size = flistxattr(fd, NULL, 0, 0);
#else
    ssize_t size = flistxattr(fd, NULL, 0);
    if (size < 0 && errno == ENOSYS) return 0;
#endif
    if (size > 0) return 1;
    if (size < 0 && errno != ENOTSUP && errno != EOPNOTSUPP) {
        set_errno_err(err, cap, "flistxattr", errno);
        return -1;
    }
#if defined(__APPLE__) && (!defined(TARGET_OS_IPHONE) || !TARGET_OS_IPHONE)
    acl_t acl = acl_get_fd_np(fd, ACL_TYPE_EXTENDED);
    if (acl) {
        acl_entry_t entry;
        int present = acl_get_entry(acl, ACL_FIRST_ENTRY, &entry) == 0;
        acl_free(acl);
        return present;
    }
    if (errno != ENOENT && errno != ENOTSUP && errno != EOPNOTSUPP) {
        set_errno_err(err, cap, "acl_get_fd_np", errno);
        return -1;
    }
#endif
    return 0;
#else
    (void)handle;
    set_err(err, cap, PION_IOERR_UNSUPPORTED, "unsupported: file_has_extra_metadata");
    return -1;
#endif
}

static int64_t sat_mul_i64(uint64_t a, uint64_t b) {
    if (a == 0 || b == 0) return 0;
    if (a > (uint64_t)INT64_MAX / b) return INT64_MAX;
    return (int64_t)(a * b);
}

/* `out` (3 x int64): available_bytes, free_bytes, total_bytes. */
int32_t pion_fs_std_disk_free(const char *path, int32_t len, int64_t *out,
                              char *err_buf, int32_t err_cap) {
    if (!check_path(path, len, err_buf, err_cap)) return -1;
#ifdef __APPLE__
    /* macOS statvfs truncates block counts to 32-bit fsblkcnt_t (>16 TiB);
     * statfs reports 64-bit f_bavail/f_bfree/f_blocks with f_bsize. */
    struct statfs st;
    int rc;
    do {
        rc = statfs(path, &st);
    } while (rc != 0 && errno == EINTR);
    if (rc != 0) {
        set_errno_err(err_buf, err_cap, "statfs failed", errno);
        return -1;
    }
    uint64_t unit = (uint64_t)st.f_bsize;
    out[0] = sat_mul_i64((uint64_t)st.f_bavail, unit);
    out[1] = sat_mul_i64((uint64_t)st.f_bfree, unit);
    out[2] = sat_mul_i64((uint64_t)st.f_blocks, unit);
#else
    struct statvfs st;
    int rc;
    do {
        rc = statvfs(path, &st);
    } while (rc != 0 && errno == EINTR);
    if (rc != 0) {
        set_errno_err(err_buf, err_cap, "statvfs failed", errno);
        return -1;
    }
    uint64_t unit = st.f_frsize ? (uint64_t)st.f_frsize : (uint64_t)st.f_bsize;
    /* Guard against root-reserved overcommit wraparound on ext4/etc. */
    uint64_t bavail = ((int64_t)st.f_bavail < 0 || (st.f_blocks > 0 && (uint64_t)st.f_bavail > (uint64_t)st.f_blocks))
                          ? 0ULL
                          : (uint64_t)st.f_bavail;
    out[0] = sat_mul_i64(bavail, unit);
    out[1] = sat_mul_i64((uint64_t)st.f_bfree, unit);
    out[2] = sat_mul_i64((uint64_t)st.f_blocks, unit);
#endif
    return 0;
}

int32_t pion_fs_std_rmdir(const char *path, int32_t len, char *err_buf, int32_t err_cap) {
    if (!check_path(path, len, err_buf, err_cap)) return -1;
    if (rmdir(path) != 0) {
        set_errno_err(err_buf, err_cap, "rmdir failed", errno);
        return -1;
    }
    return 0;
}

int32_t pion_fs_std_unlink(const char *path, int32_t len, char *err_buf, int32_t err_cap) {
    if (!check_path(path, len, err_buf, err_cap)) return -1;
    if (unlink(path) != 0) {
        int e = errno;
        /* macOS answers EPERM for a directory where Linux says EISDIR. */
        struct stat st;
        if (e == EPERM && lstat(path, &st) == 0 && S_ISDIR(st.st_mode)) {
            set_errno_err_kind(err_buf, err_cap, PION_IOERR_IS_A_DIRECTORY, "unlink failed", e);
        } else {
            set_errno_err(err_buf, err_cap, "unlink failed", e);
        }
        return -1;
    }
    return 0;
}

static int mode_kind(mode_t mode) {
    if (S_ISREG(mode)) return FS_K_FILE;
    if (S_ISDIR(mode)) return FS_K_DIR;
    if (S_ISLNK(mode)) return FS_K_LINK;
    return FS_K_OTHER;
}

static int kind_of_dtype(int dirfd, const char *name, unsigned char dt) {
    switch (dt) {
    case DT_REG: return FS_K_FILE;
    case DT_DIR: return FS_K_DIR;
    case DT_LNK: return FS_K_LINK;
    case DT_UNKNOWN: break;
    default: return FS_K_OTHER;
    }
    struct stat st;
    if (fstatat(dirfd, name, &st, AT_SYMLINK_NOFOLLOW) != 0) return FS_K_OTHER;
    return mode_kind(st.st_mode);
}

static char *list_fd(int fd, int32_t format, int64_t *len_out, char *err_buf, int32_t err_cap);

char *pion_fs_dir_list(int64_t h, int32_t meta, int64_t *len_out, char *err_buf, int32_t err_cap) {
    int fd = fcntl((int)h, F_DUPFD_CLOEXEC, 0);
    return list_fd(fd, meta ? LIST_META : LIST_ENTRIES, len_out, err_buf, err_cap);
}

char *pion_fs_std_read_dir(const char *path, int32_t len, int32_t format, int64_t *len_out,
                           char *err_buf, int32_t err_cap) {
    if (!check_path(path, len, err_buf, err_cap)) return NULL;
    int fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    return list_fd(fd, format, len_out, err_buf, err_cap);
}

static char *list_fd(int fd, int32_t format, int64_t *len_out, char *err_buf, int32_t err_cap) {
    if (fd < 0) {
        set_errno_err(err_buf, err_cap, "opendir failed", errno);
        return NULL;
    }
    DIR *d = fdopendir(fd);
    if (!d) {
        int e = errno;
        close(fd);
        set_errno_err(err_buf, err_cap, "opendir failed", e);
        return NULL;
    }
    /* A duplicate shares its offset with the anchor. */
    rewinddir(d);
    DirList list = {0};
    int fail = 0;
    for (;;) {
        if (fail) break;
        errno = 0;
        struct dirent *de = readdir(d);
        if (!de) {
            if (errno != 0) fail = errno;
            break;
        }
        const char *nm = de->d_name;
        if (nm[0] == '.' && (nm[1] == '\0' || (nm[1] == '.' && nm[2] == '\0'))) continue;
        int kind = 0;
        unsigned mode = 0;
        if (format == LIST_META) {
            struct stat st;
            if (fstatat(dirfd(d), nm, &st, AT_SYMLINK_NOFOLLOW) != 0) {
                if (errno == ENOENT) continue;
                fail = errno;
                break;
            }
            kind = mode_kind(st.st_mode);
            mode = st.st_mode & 07777;
        } else if (format != LIST_NAMES) {
            kind = kind_of_dtype(dirfd(d), nm, de->d_type);
        }
        if (!list_append(&list, format, nm, kind, mode)) fail = ENOMEM;
    }
    closedir(d);
    char *out = fail ? NULL : list_finish(&list, format, len_out);
    if (!out) {
        free(list.data);
        set_errno_err(err_buf, err_cap, "readdir failed", fail ? fail : ENOMEM);
    }
    return out;
}

/* ---- recursive removal (CVE-2022-21658-safe) ---------------------------- */

/* Deepest directory nesting `remove_all` descends into (one descriptor and
 * one C frame per level); deeper trees fail with an error, never a crash. */
#define FS_RM_MAX_DEPTH 4096

static void set_entry_err(char *buf, int32_t cap, const char *ctx, const char *name, int err) {
    char *m = pion_ioerr_tag(buf, cap, pion_ioerr_kind_from_errno(err), err);
    if (!m) return;
    snprintf(m, (size_t)(cap - PION_IOERR_HDR), "%s: %s: %s", ctx, name, strerror(err));
}

/* Removes one entry `nm` of the directory open at `pfd`: 1 removed (or it
 * vanished), -1 error. */
static int remove_entry(int pfd, const char *nm, unsigned char dtype, int depth,
                        char *err_buf, int32_t err_cap);

/* Removes every entry under the directory open at `dfd` (consumed), never
 * following symbolic links: each child directory is entered with
 * `openat(O_NOFOLLOW | O_DIRECTORY)` relative to its parent's descriptor, so
 * swapping a directory for a symlink mid-walk makes the open fail
 * (`ELOOP` / `ENOTDIR`) and the link itself is unlinked instead. Entries that
 * vanish concurrently (`ENOENT`) are ignored. Deleting while `readdir` is
 * iterating may make some filesystems skip entries, so after any pass that
 * removed something the directory is rewound and scanned again, until a
 * pass sees no entry at all (as Go's `RemoveAll` reopens it). */
static int remove_dir_contents(int dfd, int depth, char *err_buf, int32_t err_cap) {
    DIR *d = fdopendir(dfd);
    if (!d) {
        int e = errno;
        close(dfd);
        set_errno_err(err_buf, err_cap, "opendir failed", e);
        return -1;
    }
    for (;;) {
        int seen = 0;
        rewinddir(d);
        for (;;) {
            errno = 0;
            struct dirent *de = readdir(d);
            if (!de) {
                if (errno != 0) {
                    int e = errno;
                    closedir(d);
                    set_errno_err(err_buf, err_cap, "readdir failed", e);
                    return -1;
                }
                break;
            }
            const char *nm = de->d_name;
            if (nm[0] == '.' && (nm[1] == '\0' || (nm[1] == '.' && nm[2] == '\0'))) continue;
            seen++;
            if (remove_entry(dirfd(d), nm, de->d_type, depth, err_buf, err_cap) < 0) {
                closedir(d);
                return -1;
            }
        }
        if (seen == 0) break;
    }
    closedir(d);
    return 0;
}

static int remove_entry(int pfd, const char *nm, unsigned char dtype, int depth,
                        char *err_buf, int32_t err_cap) {
    int is_dir = dtype == DT_DIR || dtype == DT_UNKNOWN;
    if (!is_dir) {
        if (unlinkat(pfd, nm, 0) == 0 || errno == ENOENT) return 1;
        if (errno != EISDIR && errno != EPERM) {
            set_entry_err(err_buf, err_cap, "unlink failed", nm, errno);
            return -1;
        }
        /* Linux EISDIR / macOS EPERM: it was replaced by a directory. */
    }
    int cfd = openat(pfd, nm, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (cfd < 0) {
        int e = errno;
        if (e == ENOENT) return 1;
        if (e == ENOTDIR || e == ELOOP) {
            if (unlinkat(pfd, nm, 0) == 0 || errno == ENOENT) return 1;
            e = errno;
        }
        set_entry_err(err_buf, err_cap, "open failed", nm, e);
        return -1;
    }
    if (depth + 1 > FS_RM_MAX_DEPTH) {
        close(cfd);
        set_entry_err(err_buf, err_cap, "directory tree deeper than 4096 levels", nm, ELOOP);
        return -1;
    }
    if (remove_dir_contents(cfd, depth + 1, err_buf, err_cap) != 0) return -1;
    if (unlinkat(pfd, nm, AT_REMOVEDIR) != 0 && errno != ENOENT) {
        set_entry_err(err_buf, err_cap, "rmdir failed", nm, errno);
        return -1;
    }
    return 1;
}

/* `rm -rf path`: 0 (also when `path` does not exist), -1 on error. A
 * symbolic link at `path` itself is removed, never followed. */
int32_t pion_fs_std_remove_all(const char *path, int32_t len, char *err_buf, int32_t err_cap) {
    if (!check_path(path, len, err_buf, err_cap)) return -1;
    struct stat st;
    if (lstat(path, &st) != 0) {
        if (errno == ENOENT) return 0;
        set_errno_err(err_buf, err_cap, "lstat failed", errno);
        return -1;
    }
    if (!S_ISDIR(st.st_mode)) {
        if (unlink(path) == 0 || errno == ENOENT) return 0;
        set_errno_err(err_buf, err_cap, "unlink failed", errno);
        return -1;
    }
    int fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) {
        int e = errno;
        if (e == ENOENT) return 0;
        if (e == ENOTDIR || e == ELOOP) {
            if (unlink(path) == 0 || errno == ENOENT) return 0;
            e = errno;
        }
        set_errno_err(err_buf, err_cap, "open failed", e);
        return -1;
    }
    if (remove_dir_contents(fd, 0, err_buf, err_cap) != 0) return -1;
    if (rmdir(path) != 0 && errno != ENOENT) {
        set_errno_err(err_buf, err_cap, "rmdir failed", errno);
        return -1;
    }
    return 0;
}

/* ---- copy ------------------------------------------------------------- */

static int64_t copy_loop(int in, int out, char *err_buf, int32_t err_cap) {
    size_t cap = 256 * 1024;
    char *buf = (char *)malloc(cap);
    if (!buf) {
        set_err(err_buf, err_cap, PION_IOERR_OUT_OF_MEMORY, "copy: out of memory");
        return -1;
    }
    int64_t total = 0;
    for (;;) {
        ssize_t n = read(in, buf, cap);
        if (n < 0) {
            if (errno == EINTR) continue;
            set_errno_err(err_buf, err_cap, "copy: read failed", errno);
            free(buf);
            return -1;
        }
        if (n == 0) break;
        ssize_t off = 0;
        while (off < n) {
            ssize_t m = write(out, buf + off, (size_t)(n - off));
            if (m <= 0) {
                if (m < 0 && errno == EINTR) continue;
                set_errno_err(err_buf, err_cap, "copy: write failed", m == 0 ? EIO : errno);
                free(buf);
                return -1;
            }
            off += m;
        }
        total += (int64_t)n;
    }
    free(buf);
    return total;
}

/* Copies everything readable from `in` (regular file, `sst` its stat) to
 * `out` (both at offset 0, `out` empty): macOS `fcopyfile`, Linux
 * `copy_file_range`, else a read/write loop. Bytes copied, or -1 with
 * `err_buf` set. Neither descriptor is closed. */
static int64_t copy_data(int in, int out, const struct stat *sst, char *err_buf, int32_t err_cap) {
    int64_t total = -2;
#ifdef __APPLE__
    if (fcopyfile(in, out, NULL, COPYFILE_DATA) == 0) {
        total = (int64_t)sst->st_size;
    } else if (errno == ENOTSUP || errno == EINVAL) {
        /* Not supported here: start the read/write loop from scratch. */
        if (lseek(in, 0, SEEK_SET) < 0 || lseek(out, 0, SEEK_SET) < 0 || ftruncate(out, 0) != 0) {
            set_errno_err(err_buf, err_cap, "copy: rewind after fcopyfile failed", errno);
            return -1;
        }
    } else {
        set_errno_err(err_buf, err_cap, "copy: fcopyfile failed", errno);
        return -1;
    }
#else
    (void)sst;
#endif
#if defined(__linux__) && defined(SYS_copy_file_range)
    {
        int64_t done = 0;
        for (;;) {
            ssize_t n = (ssize_t)syscall(SYS_copy_file_range, in, NULL, out, NULL, (size_t)1 << 30, 0u);
            if (n < 0) {
                if (errno == EINTR) continue;
                if (done == 0 && (errno == ENOSYS || errno == EXDEV || errno == EINVAL ||
                                  errno == EOPNOTSUPP || errno == EPERM || errno == EBADF)) {
                    break; /* not supported here: fall back */
                }
                set_errno_err(err_buf, err_cap, "copy: copy_file_range failed", errno);
                return -1;
            }
            if (n == 0) {
                /* procfs / sysfs report size 0 and copy_file_range copies
                 * nothing from them: a first call returning 0 falls back to
                 * read/write (Go does the same); an empty file just reads 0. */
                if (done > 0) total = done;
                break;
            }
            done += (int64_t)n;
        }
    }
#endif
    if (total == -2) total = copy_loop(in, out, err_buf, err_cap);
    return total;
}

/* Copies the contents and permission bits of regular file `src` to `dst`
 * (created or truncated). Bytes copied, or -1. macOS tries `fclonefileat`
 * (APFS copy-on-write) when `dst` does not exist yet, Linux
 * `copy_file_range`; both fall back to a read/write loop. */
int64_t pion_fs_std_copy_file(const char *src, int32_t slen, const char *dst, int32_t dlen, int32_t exclusive,
                              char *err_buf, int32_t err_cap) {
    if (!check_path(src, slen, err_buf, err_cap) || !check_path(dst, dlen, err_buf, err_cap)) return -1;
    int in = open(src, O_RDONLY | O_CLOEXEC | (exclusive ? O_NOFOLLOW | O_NONBLOCK : 0));
    if (in < 0) {
        set_errno_err(err_buf, err_cap, "copy: open source failed", errno);
        return -1;
    }
    struct stat sst;
    if (fstat(in, &sst) != 0) {
        set_errno_err(err_buf, err_cap, "copy: fstat source failed", errno);
        close(in);
        return -1;
    }
    if (!S_ISREG(sst.st_mode)) {
        set_err(err_buf, err_cap, S_ISDIR(sst.st_mode) ? PION_IOERR_IS_A_DIRECTORY : PION_IOERR_INVALID_INPUT,
                "copy: source is not a regular file");
        close(in);
        return -1;
    }
    if (exclusive) {
        mode_t mode = sst.st_mode & 0777;
        int out = open(dst, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode);
        if (out < 0) {
            set_errno_err(err_buf, err_cap, "copy: create destination failed", errno);
            close(in);
            return -1;
        }
        int64_t n = copy_loop(in, out, err_buf, err_cap);
        if (n >= 0 && fchmod(out, mode) != 0) {
            set_errno_err(err_buf, err_cap, "copy: fchmod failed", errno);
            n = -1;
        }
        if (close(in) != 0 && n >= 0) {
            set_errno_err(err_buf, err_cap, "copy: close source failed", errno);
            n = -1;
        }
        if (close(out) != 0 && n >= 0) {
            set_errno_err(err_buf, err_cap, "copy: close destination failed", errno);
            n = -1;
        }
        if (n < 0) unlink(dst);
        return n;
    }
    struct stat dst_st;
    if (stat(dst, &dst_st) == 0 && dst_st.st_dev == sst.st_dev && dst_st.st_ino == sst.st_ino) {
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, "copy: source and destination are the same file");
        close(in);
        return -1;
    }
    mode_t perm = sst.st_mode & 07777;
#ifdef __APPLE__
    if (fclonefileat(in, AT_FDCWD, dst, 0) == 0) {
        close(in);
        return (int64_t)sst.st_size;
    }
#endif
    int out = open(dst, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, perm);
    if (out < 0) {
        set_errno_err(err_buf, err_cap, "copy: open destination failed", errno);
        close(in);
        return -1;
    }
    if (fchmod(out, perm) != 0) {
        set_errno_err(err_buf, err_cap, "copy: fchmod destination failed", errno);
        close(in);
        close(out);
        return -1;
    }
    int64_t total = copy_data(in, out, &sst, err_buf, err_cap);
    if (total < 0) {
        close(in);
        close(out);
        return -1;
    }
    close(in);
    if (close(out) != 0 && total >= 0 && errno != EINTR) {
        set_errno_err(err_buf, err_cap, "copy: close destination failed", errno);
        return -1;
    }
    return total;
}

/* ---- temp / random / canonical path ------------------------------------ */

/* malloc'd temporary directory: `$TMPDIR` (trailing `/` removed) or `/tmp`
 * (`/data/local/tmp` on Android and OpenHarmony). */
char *pion_fs_std_temp_dir(void) {
    const char *t = getenv("TMPDIR");
    if (!t || !*t) {
#if defined(__ANDROID__) || defined(__OHOS__)
        t = "/data/local/tmp";
#else
        t = "/tmp";
#endif
    }
    size_t n = strlen(t);
    while (n > 1 && t[n - 1] == '/') n--;
    char *out = (char *)malloc(n + 1);
    if (!out) return NULL;
    memcpy(out, t, n);
    out[n] = '\0';
    return out;
}

/* 64 bits from the OS CSPRNG (`arc4random_buf` / `getrandom` / `/dev/urandom`). */
int64_t pion_fs_std_random(void) {
    uint64_t v = 0;
#if defined(__APPLE__)
    arc4random_buf(&v, sizeof v);
    return (int64_t)v;
#else
#if defined(SYS_getrandom)
    if (syscall(SYS_getrandom, &v, sizeof v, 0) == (long)sizeof v) return (int64_t)v;
#endif
    int fd = open("/dev/urandom", O_RDONLY | O_CLOEXEC);
    if (fd >= 0) {
        ssize_t n = read(fd, &v, sizeof v);
        close(fd);
        if (n == (ssize_t)sizeof v) return (int64_t)v;
    }
    /* Last resort: not secret, but exclusive creation still guarantees uniqueness. */
    v = (uint64_t)getpid() * 0x9E3779B97F4A7C15ull ^ (uint64_t)(uintptr_t)&v;
    return (int64_t)v;
#endif
}

/* The canonicalization below is `pion_fs_canon_path` (runtime/pion_cli.c)
 * verbatim: `realpath` when the path exists, otherwise the longest existing
 * prefix is resolved (symlinks followed, at most 32 hops, `ELOOP` refused)
 * and the missing tail appended with `.`/`..` folded. */
static char *canon_strdup(const char *s) {
    size_t n = strlen(s);
    char *p = (char *)malloc(n + 1);
    if (p) memcpy(p, s, n + 1);
    return p;
}

static char *canon_readlink(const char *path) {
    char *buf = NULL;
    for (size_t cap = 256;; cap *= 2) {
        char *nb = (char *)realloc(buf, cap);
        if (!nb) {
            free(buf);
            return NULL;
        }
        buf = nb;
        ssize_t n = readlink(path, buf, cap);
        if (n < 0) {
            free(buf);
            return NULL;
        }
        if ((size_t)n < cap) {
            buf[n] = '\0';
            return buf;
        }
        if (cap >= (1u << 20)) {
            free(buf);
            return NULL;
        }
    }
}

static char *canon_join_norm(const char *base, const char *tail) {
    size_t rlen = strlen(base);
    size_t tlen = tail ? strlen(tail) : 0;
    char *buf = (char *)malloc(rlen + tlen + 2);
    if (!buf) return NULL;
    memcpy(buf, base, rlen);
    size_t out_len = rlen;
    while (out_len > 1 && buf[out_len - 1] == '/') out_len--;
    const char *p = tail ? tail : "";
    int missing_depth = 0;
    int left_existing = 0;
    while (*p) {
        while (*p == '/') p++;
        if (!*p) break;
        if (left_existing && missing_depth == 0) {
            size_t rem = strlen(p);
            if (out_len == 0 || buf[out_len - 1] != '/') buf[out_len++] = '/';
            memcpy(buf + out_len, p, rem);
            out_len += rem;
            break;
        }
        const char *seg = p;
        while (*p && *p != '/') p++;
        size_t slen = (size_t)(p - seg);
        if (slen == 1 && seg[0] == '.') continue;
        if (slen == 2 && seg[0] == '.' && seg[1] == '.') {
            while (out_len > 1 && buf[out_len - 1] != '/') out_len--;
            if (out_len > 1) out_len--;
            if (missing_depth > 0) missing_depth--;
            else left_existing = 1;
            continue;
        }
        if (out_len == 0 || buf[out_len - 1] != '/') buf[out_len++] = '/';
        memcpy(buf + out_len, seg, slen);
        out_len += slen;
        missing_depth++;
        left_existing = 1;
    }
    buf[out_len] = '\0';
    return buf;
}

static char *canon_splice_symlink(const char *prefix, const char *tgt, const char *tail) {
    size_t tlen = strlen(tgt);
    size_t tail_len = tail ? strlen(tail) : 0;
    if (tgt[0] == '/') {
        size_t need = tlen + (tail_len > 0 ? 1 + tail_len : 0) + 1;
        char *out = (char *)malloc(need);
        if (!out) return NULL;
        memcpy(out, tgt, tlen);
        size_t pos = tlen;
        if (tail_len > 0) {
            if (pos == 0 || out[pos - 1] != '/') out[pos++] = '/';
            memcpy(out + pos, tail, tail_len);
            pos += tail_len;
        }
        out[pos] = '\0';
        return out;
    }
    const char *last_slash = strrchr(prefix, '/');
    const char *dir = ".";
    size_t dlen = 1;
    if (last_slash) {
        if (last_slash == prefix) {
            dir = "/";
            dlen = 1;
        } else {
            dir = prefix;
            dlen = (size_t)(last_slash - prefix);
        }
    }
    size_t need = dlen + 1 + tlen + (tail_len > 0 ? 1 + tail_len : 0) + 1;
    char *out = (char *)malloc(need);
    if (!out) return NULL;
    memcpy(out, dir, dlen);
    size_t pos = dlen;
    if (pos == 0 || out[pos - 1] != '/') out[pos++] = '/';
    memcpy(out + pos, tgt, tlen);
    pos += tlen;
    if (tail_len > 0) {
        if (pos == 0 || out[pos - 1] != '/') out[pos++] = '/';
        memcpy(out + pos, tail, tail_len);
        pos += tail_len;
    }
    out[pos] = '\0';
    return out;
}

static char *canon_path(const char *path) {
    if (!path || path[0] == '\0') return NULL;
    char *cur = canon_strdup(path);
    if (!cur) return NULL;
    int hops = 0;
    for (;;) {
        char *rp = realpath(cur, NULL);
        if (rp) {
            free(cur);
            return rp;
        }
        if (errno == ELOOP) {
            free(cur);
            return NULL;
        }
        size_t clen = strlen(cur);
        char *work = (char *)malloc(clen + 1);
        if (!work) {
            free(cur);
            return NULL;
        }
        memcpy(work, cur, clen + 1);

        const char *prefix = NULL;
        const char *tail = "";
        struct stat st;
        int is_sym = 0;

        if (lstat(work, &st) == 0) {
            prefix = work;
            tail = "";
            is_sym = S_ISLNK(st.st_mode);
        } else {
            size_t cut = clen;
            while (cut > 0) {
                size_t s = cut;
                while (s > 0 && work[s - 1] != '/') s--;
                if (s == 0) {
                    prefix = ".";
                    tail = cur;
                    is_sym = 0;
                    break;
                }
                size_t slash = s - 1;
                if (slash == 0) {
                    prefix = "/";
                    tail = cur + 1;
                    is_sym = 0;
                    break;
                }
                work[slash] = '\0';
                if (lstat(work, &st) == 0) {
                    prefix = work;
                    tail = cur + slash + 1;
                    is_sym = S_ISLNK(st.st_mode);
                    break;
                }
                if (errno == ELOOP) {
                    free(work);
                    free(cur);
                    return NULL;
                }
                cut = slash;
            }
        }

        if (!prefix) {
            free(work);
            free(cur);
            return NULL;
        }

        if (is_sym) {
            if (++hops > 32) {
                free(work);
                free(cur);
                errno = ELOOP;
                return NULL;
            }
            char *tgt = canon_readlink(prefix);
            if (!tgt) {
                free(work);
                free(cur);
                return NULL;
            }
            char *next = canon_splice_symlink(prefix, tgt, tail);
            free(tgt);
            free(work);
            free(cur);
            if (!next) return NULL;
            cur = next;
            continue;
        }

        rp = realpath(prefix, NULL);
        free(work);
        if (!rp) {
            free(cur);
            return NULL;
        }
        char *collapsed = canon_join_norm(rp, tail);
        free(rp);
        if (!collapsed) {
            free(cur);
            return NULL;
        }
        if (strcmp(collapsed, cur) != 0) {
            if (++hops > 32) {
                free(collapsed);
                free(cur);
                errno = ELOOP;
                return NULL;
            }
            free(cur);
            cur = collapsed;
            continue;
        }
        free(cur);
        return collapsed;
    }
}

char *pion_fs_std_canonicalize_existing(const char *path, int32_t len, char *err_buf, int32_t err_cap) {
    if (!check_path(path, len, err_buf, err_cap)) return NULL;
    char *out = realpath(path, NULL);
    if (!out) set_errno_err(err_buf, err_cap, "realpath failed", errno);
    return out;
}

char *pion_fs_std_canonicalize(const char *path, int32_t len, char *err_buf, int32_t err_cap) {
    if (!check_path(path, len, err_buf, err_cap)) return NULL;
    errno = 0;
    char *out = canon_path(path);
    if (!out) {
        int e = errno;
        if (e != 0) set_errno_err(err_buf, err_cap, "canonicalize failed", e);
        else set_err(err_buf, err_cap, PION_IOERR_OTHER, "canonicalize failed");
    }
    return out;
}

/* ---- advisory locks ---------------------------------------------------- */

/* `flock` on the handle's open file description (released by the kernel when
 * the last descriptor closes, e.g. the holder is killed). 0 acquired, 1 held
 * by someone else (non-blocking only), -1 error. */
int32_t pion_fs_std_lock(int64_t h, int32_t ranges, int32_t shared, int32_t nonblock, char *err_buf, int32_t err_cap) {
    (void)ranges;
    if (h < 0) {
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, "lock: file is closed");
        return -1;
    }
    int op = (shared ? LOCK_SH : LOCK_EX) | (nonblock ? LOCK_NB : 0);
    int rc;
    do {
        rc = flock((int)h, op);
    } while (rc != 0 && errno == EINTR);
    if (rc == 0) return 0;
    if (nonblock && errno == EWOULDBLOCK) return 1;
    set_errno_err(err_buf, err_cap, "flock failed", errno);
    return -1;
}

int32_t pion_fs_std_unlock(int64_t h, int32_t ranges, char *err_buf, int32_t err_cap) {
    (void)ranges;
    if (h < 0) {
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, "unlock: file is closed");
        return -1;
    }
    int rc;
    do {
        rc = flock((int)h, LOCK_UN);
    } while (rc != 0 && errno == EINTR);
    if (rc != 0) {
        set_errno_err(err_buf, err_cap, "flock(LOCK_UN) failed", errno);
        return -1;
    }
    return 0;
}

/* 0 success, 1 nonblocking contention (leaves errno), -1 error. */
static int record_lock_range(int64_t h, int64_t offset, int64_t len, int type,
                             int cmd, struct flock *fl, char *err_buf, int32_t err_cap) {
    if (h < 0 || !fs_normalize_lock_range(&offset, &len)) {
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT,
                h < 0 ? "record lock: file is closed" : "invalid record lock range");
        return -1;
    }
    *fl = (struct flock){ .l_type = type, .l_whence = SEEK_SET, .l_start = offset, .l_len = len };
    int rc;
    do {
        rc = fcntl((int)h, cmd, fl);
    } while (rc != 0 && errno == EINTR);
    if (rc == 0) return 0;
    int e = errno;
    if (cmd == F_SETLK && type != F_UNLCK && (e == EACCES || e == EAGAIN)) return 1;
    const char *step = cmd == F_GETLK ? "fcntl(F_GETLK) failed" :
                       cmd == F_SETLKW ? "fcntl(F_SETLKW) failed" : "fcntl(F_SETLK) failed";
    set_errno_err(err_buf, err_cap, step, e);
    return -1;
}

int32_t pion_fs_std_lock_range(int64_t h, int64_t offset, int64_t len, int32_t shared,
                               int32_t nonblock, char *err_buf, int32_t err_cap) {
    struct flock fl;
    return record_lock_range(h, offset, len, shared ? F_RDLCK : F_WRLCK,
                             nonblock ? F_SETLK : F_SETLKW, &fl, err_buf, err_cap);
}

int32_t pion_fs_std_unlock_range(int64_t h, int64_t offset, int64_t len, char *err_buf, int32_t err_cap) {
    struct flock fl;
    return record_lock_range(h, offset, len, F_UNLCK, F_SETLK, &fl, err_buf, err_cap);
}

int32_t pion_fs_std_mark_lock_owner(int64_t h, char *err_buf, int32_t err_cap) {
    if (h < 0) {
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, "mark_lock_owner: file is closed");
        return -1;
    }
    struct flock fl;
    int rc = record_lock_range(h, 0, 0, F_WRLCK, F_SETLK, &fl, err_buf, err_cap);
    if (rc != 1) return rc;
    set_errno_err_kind(err_buf, err_cap, PION_IOERR_WOULD_BLOCK, "fcntl(F_SETLK) failed", errno);
    return -1;
}

/* 0 unlocked, 1 shared with PID, 2 shared without PID, 3 exclusive with PID,
 * 4 exclusive without PID, -1 error. F_GETLK inspects a hypothetical shared
 * or exclusive lock. */
int32_t pion_fs_std_lock_owner_range_kind(int64_t h, int64_t offset, int64_t len, int32_t shared,
                                         int64_t *out_pid, char *err_buf, int32_t err_cap) {
    struct flock fl;
    if (record_lock_range(h, offset, len, shared ? F_RDLCK : F_WRLCK,
                          F_GETLK, &fl, err_buf, err_cap) < 0) return -1;
    if (fl.l_type == F_UNLCK) return 0;
    int32_t base = fl.l_type == F_RDLCK ? 1 : 3;
    if (fl.l_pid <= 0) return base + 1;
    *out_pid = (int64_t)fl.l_pid;
    return base;
}

/* 0 unlocked, 1 conflicting lock with a PID, 2 conflicting lock with no PID,
 * -1 error. F_GETLK inspects a hypothetical shared or exclusive lock. */
int32_t pion_fs_std_lock_owner_range(int64_t h, int64_t offset, int64_t len, int32_t shared,
                                    int64_t *out_pid, char *err_buf, int32_t err_cap) {
    int32_t rc = pion_fs_std_lock_owner_range_kind(h, offset, len, shared, out_pid, err_buf, err_cap);
    if (rc <= 0) return rc;
    return (rc == 1 || rc == 3) ? 1 : 2;
}

int32_t pion_fs_std_lock_owner(int64_t h, int64_t *out_pid, char *err_buf, int32_t err_cap) {
    if (h < 0) {
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, "lock_owner: file is closed");
        return -1;
    }
    return pion_fs_std_lock_owner_range(h, 0, 0, 0, out_pid, err_buf, err_cap);
}

/* ---- shared mappings ---------------------------------------------------- */

/* The address of byte `offset` of the file, mapped readable, writable and
 * shared for `len` bytes, or 0 on error. The kernel wants a page boundary, so
 * the mapping starts at the one at or before `offset`. Opens, duplicates and
 * closes no descriptor (closing one would drop the process's record locks). */
int64_t pion_fs_std_map_shared(int64_t h, int64_t offset, int32_t len, char *err_buf, int32_t err_cap) {
    if (h < 0 || !fs_map_range_ok(offset, len)) {
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, h < 0 ? fs_map_closed : fs_map_range);
        return 0;
    }
    struct stat st;
    if (fstat((int)h, &st) != 0) {
        set_errno_err(err_buf, err_cap, "fstat failed", errno);
        return 0;
    }
    if (!S_ISREG(st.st_mode)) {
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, fs_map_kind);
        return 0;
    }
    if (st.st_size < offset + len) {
        set_err(err_buf, err_cap, PION_IOERR_UNEXPECTED_EOF, fs_map_short);
        return 0;
    }
    int64_t skew = offset & (sysconf(_SC_PAGESIZE) - 1);
    void *p = mmap(NULL, (size_t)(len + skew), PROT_READ | PROT_WRITE, MAP_SHARED, (int)h, (off_t)(offset - skew));
    if (p == MAP_FAILED) {
        set_errno_err(err_buf, err_cap, "mmap failed", errno);
        return 0;
    }
    return (int64_t)((uintptr_t)p + (uintptr_t)skew);
}

/* `len` zero bytes of this process alone. */
int64_t pion_fs_std_map_anonymous(int32_t len, char *err_buf, int32_t err_cap) {
    if (!fs_map_range_ok(0, len)) {
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, fs_map_length);
        return 0;
    }
    void *p = mmap(NULL, (size_t)len, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (p == MAP_FAILED) {
        set_errno_err(err_buf, err_cap, "mmap failed", errno);
        return 0;
    }
    return (int64_t)(uintptr_t)p;
}

/* `at` and `len` as the function that mapped them returned and took them. */
int32_t pion_fs_std_unmap(int64_t at, int32_t len, char *err_buf, int32_t err_cap) {
    int64_t skew = at & (sysconf(_SC_PAGESIZE) - 1);
    if (munmap((void *)(uintptr_t)(at - skew), (size_t)(len + skew)) != 0) {
        set_errno_err(err_buf, err_cap, "munmap failed", errno);
        return -1;
    }
    return 0;
}

/* ---- atomic exchange, symlinks ------------------------------------------ */

/* `rename(from, to)`: atomically replaces an existing `to` (a file, or an
 * empty directory when `from` is one); never copies across filesystems
 * (EXDEV). */
int32_t pion_fs_std_rename(const char *from, int32_t flen, const char *to, int32_t tlen,
                           char *err_buf, int32_t err_cap) {
    if (!check_path(from, flen, err_buf, err_cap) || !check_path(to, tlen, err_buf, err_cap)) return -1;
    if (rename(from, to) != 0) {
        set_errno_err(err_buf, err_cap, "rename failed", errno);
        return -1;
    }
    return 0;
}

/* Atomically swaps the entries at `a` and `b` (both must exist): Linux
 * `renameat2(RENAME_EXCHANGE)`, macOS / iOS `renamex_np(RENAME_SWAP)`.
 * 0 ok, -2 not supported by this kernel / filesystem, -1 other error. */
int32_t pion_fs_std_rename_exchange(const char *a, int32_t alen, const char *b, int32_t blen,
                                    char *err_buf, int32_t err_cap) {
    if (!check_path(a, alen, err_buf, err_cap) || !check_path(b, blen, err_buf, err_cap)) return -1;
    int rc;
#if defined(__APPLE__)
    rc = renamex_np(a, b, RENAME_SWAP);
#elif defined(__linux__) && defined(SYS_renameat2)
    rc = (int)syscall(SYS_renameat2, AT_FDCWD, a, AT_FDCWD, b, 2u /* RENAME_EXCHANGE */);
#else
    errno = ENOSYS;
    rc = -1;
#endif
    if (rc == 0) return 0;
    int e = errno;
    if (e == ENOSYS || e == ENOTSUP || e == EOPNOTSUPP || e == EINVAL) {
        set_errno_err_kind(err_buf, err_cap, PION_IOERR_UNSUPPORTED, "unsupported: rename_exchange", e);
        return -2;
    }
    set_errno_err(err_buf, err_cap, "rename_exchange failed", e);
    return -1;
}

/* Renames `from` to `to` only if nothing is at `to` (a file, a directory,
 * empty or not, or a link, dangling included): Linux
 * `renameat2(RENAME_NOREPLACE)`, macOS / iOS `renameatx_np(RENAME_EXCL)`.
 * The kernel checks and renames in one step; there is no fallback that
 * checks first. 0 ok, -2 not supported by this kernel / filesystem, -1 other
 * error (`EEXIST`: AlreadyExists). */
int32_t pion_fs_dir_rename_noreplace(int64_t src, const char *from, int64_t dst, const char *to,
                                    char *err_buf, int32_t err_cap) {
    (void)src;
    (void)dst;
    int rc;
#if defined(__APPLE__)
    rc = renameatx_np((int)src, from, (int)dst, to, RENAME_EXCL);
#elif defined(__linux__) && defined(SYS_renameat2)
    rc = (int)syscall(SYS_renameat2, (int)src, from, (int)dst, to, 1u /* RENAME_NOREPLACE */);
#else
    errno = ENOSYS;
    rc = -1;
#endif
    if (rc == 0) return 0;
    int e = errno;
    if (e == ENOSYS || e == ENOTSUP || e == EOPNOTSUPP || e == EINVAL) {
        set_errno_err_kind(err_buf, err_cap, PION_IOERR_UNSUPPORTED, "unsupported: rename_noreplace", e);
        return -2;
    }
    set_errno_err(err_buf, err_cap, "rename failed", e);
    return -1;
}

int32_t pion_fs_std_rename_noreplace(const char *from, int32_t flen, const char *to, int32_t tlen,
                                     char *err_buf, int32_t err_cap) {
    if (!check_path(from, flen, err_buf, err_cap) || !check_path(to, tlen, err_buf, err_cap)) return -1;
    return pion_fs_dir_rename_noreplace(AT_FDCWD, from, AT_FDCWD, to, err_buf, err_cap);
}

/* `symlink(target, link)`; the target is stored verbatim. */
int32_t pion_fs_std_symlink(const char *target, int32_t tlen, const char *link, int32_t llen, int32_t kind,
                            char *err_buf, int32_t err_cap) {
    if (!check_path(target, tlen, err_buf, err_cap) || !check_path(link, llen, err_buf, err_cap)) return -1;
    (void)kind;
    if (symlink(target, link) != 0) {
        set_errno_err(err_buf, err_cap, "symlink failed", errno);
        return -1;
    }
    return 0;
}

/* ---- permissions, links, atomic writes, tree copy ----------------------- */

/* `chmod(path, mode)`: follows a final symlink, as chmod(2) does. */
int32_t pion_fs_std_chmod(const char *path, int32_t len, int32_t mode, char *err_buf, int32_t err_cap) {
    if (!check_path(path, len, err_buf, err_cap)) return -1;
    if (mode < 0 || mode > 07777) {
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, "mode must be within 0..0o7777");
        return -1;
    }
    int rc;
    do {
        rc = chmod(path, (mode_t)mode);
    } while (rc != 0 && errno == EINTR);
    if (rc != 0) {
        set_errno_err(err_buf, err_cap, "chmod failed", errno);
        return -1;
    }
    return 0;
}

/* malloc'd target of the symlink `name` in directory `dfd` (`AT_FDCWD` for a
 * plain path), grown until it fits; NULL with `errno` set on failure
 * (`EINVAL`: not a symlink). */
static char *readlink_at(int dfd, const char *name) {
    char *buf = NULL;
    for (size_t cap = 256;; cap *= 2) {
        char *nb = (char *)realloc(buf, cap);
        if (!nb) {
            free(buf);
            errno = ENOMEM;
            return NULL;
        }
        buf = nb;
        ssize_t n = readlinkat(dfd, name, buf, cap);
        if (n < 0) {
            int e = errno;
            free(buf);
            errno = e;
            return NULL;
        }
        if ((size_t)n < cap) {
            buf[n] = '\0';
            return buf;
        }
        if (cap >= ((size_t)1 << 20)) {
            free(buf);
            errno = ENAMETOOLONG;
            return NULL;
        }
    }
}

/* malloc'd target of the symlink `path` (stored verbatim), or NULL. */
char *pion_fs_std_readlink(const char *path, int32_t len, char *err_buf, int32_t err_cap) {
    if (!check_path(path, len, err_buf, err_cap)) return NULL;
    char *t = readlink_at(AT_FDCWD, path);
    if (!t) {
        int e = errno;
        set_errno_err(err_buf, err_cap, e == EINVAL ? "readlink failed: not a symbolic link" : "readlink failed", e);
    }
    return t;
}

/* Test seam: `pionc test std/fs` (csrc/fs_test_posix.c) installs a callback
 * that runs between `copy_all`'s classification of a source entry and its
 * opening, to change the tree exactly there. Always NULL in programs. */
void (*pion_fs_std_copy_hook)(int dirfd, const char *name) = NULL;

/* Directory part of `path` (malloc'd; "." when there is none, "/" for a
 * top-level name) and a pointer to the last component. */
static char *split_dir(const char *path, const char **base) {
    const char *slash = strrchr(path, '/');
    if (!slash) {
        *base = path;
        return canon_strdup(".");
    }
    *base = slash + 1;
    size_t n = (size_t)(slash - path);
    while (n > 0 && path[n - 1] == '/') n--;
    if (n == 0) return canon_strdup("/");
    char *d = (char *)malloc(n + 1);
    if (!d) return NULL;
    memcpy(d, path, n);
    d[n] = '\0';
    return d;
}

/* Flushes `fd` to stable storage: `F_FULLFSYNC` on Apple (plain `fsync`
 * there leaves data in the drive cache), falling back to `fsync` where the
 * filesystem does not support it. */
static int full_sync(int fd) {
#ifdef __APPLE__
    if (fcntl(fd, F_FULLFSYNC) == 0) return 0;
#endif
    int rc;
    do {
        rc = fsync(fd);
    } while (rc != 0 && errno == EINTR);
    return rc;
}

/* Atomic replace, in three steps (`write_atomic` is create + write +
 * commit):
 *  - `atomic_create`: a new temporary (named by the caller) is created with
 *    `O_EXCL` beside the target, so the final step is a same-directory
 *    rename; the target's directory stays open for that rename and its
 *    `fsync`, and the permission bits of an existing regular-file target are
 *    remembered;
 *  - `atomic_commit`: the temporary gets those bits (a new file keeps `0666`
 *    under the umask), is flushed (`F_FULLFSYNC` / `fsync`), closed and
 *    renamed over the target, then the directory is flushed so the rename is
 *    durable too; a failure before the rename removes the temporary;
 *  - `atomic_abort`: closes and removes the temporary.
 * Commit and abort always consume both descriptors. */

/* Creates the temporary `tname` (chosen by the caller, `fs.pion`
 * `atomic_temp_name`) beside `path`: its malloc'd path, or NULL on error
 * (`*fd_out` -2 when the name is taken: pick another). `*fd_out` its
 * descriptor, `*dir_out` the target directory's, `*mode_out` the bits to
 * give it on commit (-1: leave as created). */
char *pion_fs_std_atomic_create(const char *path, int32_t len, const char *tname, int32_t tlen,
                                int64_t *fd_out, int64_t *dir_out, int64_t *mode_out,
                                char *err_buf, int32_t err_cap) {
    *fd_out = -1;
    if (!check_path(path, len, err_buf, err_cap) || !check_path(tname, tlen, err_buf, err_cap)) return NULL;
    const char *base = NULL;
    char *dir = split_dir(path, &base);
    if (!dir) {
        set_err(err_buf, err_cap, PION_IOERR_OUT_OF_MEMORY, "out of memory");
        return NULL;
    }
    if (base[0] == '\0' || strcmp(base, ".") == 0 || strcmp(base, "..") == 0) {
        free(dir);
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, "path must name a file");
        return NULL;
    }
    int dfd = open(dir, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (dfd < 0) {
        free(dir);
        set_errno_err(err_buf, err_cap, "open directory failed", errno);
        return NULL;
    }
    struct stat tst;
    int keep_mode = -1;
    if (fstatat(dfd, base, &tst, AT_SYMLINK_NOFOLLOW) == 0) {
        if (S_ISDIR(tst.st_mode)) {
            free(dir);
            close(dfd);
            set_err(err_buf, err_cap, PION_IOERR_IS_A_DIRECTORY, "target is a directory");
            return NULL;
        }
        if (S_ISREG(tst.st_mode)) keep_mode = (int)(tst.st_mode & 07777);
    } else if (errno != ENOENT) {
        int e = errno;
        free(dir);
        close(dfd);
        set_errno_err(err_buf, err_cap, "lstat target failed", e);
        return NULL;
    }
    size_t dl = strlen(dir);
    char *tmp = (char *)malloc(dl + (size_t)tlen + 2);
    if (!tmp) {
        free(dir);
        close(dfd);
        set_err(err_buf, err_cap, PION_IOERR_OUT_OF_MEMORY, "out of memory");
        return NULL;
    }
    /* `tmp` holds `<dir>/<tname>`; the name alone is what openat uses. */
    int slash = !(dl == 1 && dir[0] == '/');
    snprintf(tmp, dl + (size_t)tlen + 2, "%s%s%s", dir, slash ? "/" : "", tname);
    int fd;
    do {
        fd = openat(dfd, tname, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, keep_mode >= 0 ? 0600 : 0666);
    } while (fd < 0 && errno == EINTR);
    free(dir);
    if (fd < 0) {
        int e = errno;
        free(tmp);
        close(dfd);
        set_errno_err(err_buf, err_cap, "create temporary failed", e);
        if (e == EEXIST) *fd_out = -2; /* the caller picks another name */
        return NULL;
    }
    *fd_out = fd;
    *dir_out = dfd;
    *mode_out = keep_mode;
    return tmp;
}

/* The last component of a path (a temporary or target already checked). */
static const char *last_name(const char *p) {
    const char *slash = strrchr(p, '/');
    return slash ? slash + 1 : p;
}

int32_t pion_fs_std_atomic_abort(int64_t fd, int64_t dirfd, const char *tmp, int32_t tlen,
                                 char *err_buf, int32_t err_cap) {
    (void)tlen;
    if (fd >= 0) close((int)fd);
    int32_t rc = 0;
    if (dirfd >= 0) {
        if (unlinkat((int)dirfd, last_name(tmp), 0) != 0 && errno != ENOENT) {
            set_errno_err(err_buf, err_cap, "remove temporary failed", errno);
            rc = -1;
        }
        close((int)dirfd);
    }
    return rc;
}

/* After a failure whose error is already in `rec`: removes the temporary
 * (`atomic_abort`); if that fails too, says so in the message (kind and code
 * stay those of the first failure). */
static void abort_noting(int64_t fd, int64_t dirfd, const char *tmp, int32_t tlen, char *rec, int32_t cap) {
    char scratch[PION_IOERR_RECORD_CAP];
    if (pion_fs_std_atomic_abort(fd, dirfd, tmp, tlen, scratch, (int32_t)sizeof scratch) == 0) return;
    if (!rec || cap <= PION_IOERR_HDR) return;
    char *m = rec + PION_IOERR_HDR;
    size_t l = strnlen(m, (size_t)(cap - PION_IOERR_HDR));
    if (l + 1 < (size_t)(cap - PION_IOERR_HDR)) {
        snprintf(m + l, (size_t)(cap - PION_IOERR_HDR) - l, " (and the temporary could not be removed and is left behind: %s)", tmp);
    }
}

int32_t pion_fs_std_atomic_commit(int64_t fd, int64_t dirfd, const char *tmp, int32_t tlen,
                                  const char *path, int32_t plen, int64_t keep_mode,
                                  char *err_buf, int32_t err_cap) {
    (void)plen;
    if (fd < 0 || dirfd < 0) {
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, "the temporary file was closed before commit");
        abort_noting(fd, dirfd, tmp, tlen, err_buf, err_cap);
        return -1;
    }
    int ok = 1;
    if (keep_mode >= 0 && fchmod((int)fd, (mode_t)keep_mode) != 0) {
        set_errno_err(err_buf, err_cap, "fchmod failed", errno);
        ok = 0;
    }
    if (ok && full_sync((int)fd) != 0) {
        set_errno_err(err_buf, err_cap, "fsync failed", errno);
        ok = 0;
    }
    if (close((int)fd) != 0 && ok && errno != EINTR) {
        set_errno_err(err_buf, err_cap, "close failed", errno);
        ok = 0;
    }
    if (ok && renameat((int)dirfd, last_name(tmp), (int)dirfd, last_name(path)) != 0) {
        int e = errno;
        set_errno_err(err_buf, err_cap, "rename failed", e);
        /* The target became a directory meanwhile. */
        if (e == EISDIR || e == ENOTEMPTY || e == EEXIST) pion_ioerr_tag(err_buf, err_cap, PION_IOERR_IS_A_DIRECTORY, e);
        ok = 0;
    }
    if (!ok) {
        abort_noting(-1, dirfd, tmp, tlen, err_buf, err_cap);
        return -1;
    }
    /* The new name is in place; make the directory entry durable too. A
     * filesystem that cannot sync directories (EINVAL / ENOTSUP) has nothing
     * more to offer. */
    int32_t rc = 0;
    if (full_sync((int)dirfd) != 0 && errno != EINVAL && errno != ENOTSUP && errno != EOPNOTSUPP) {
        set_errno_err(err_buf, err_cap, "fsync directory failed (the new content is in place)", errno);
        rc = -1;
    }
    close((int)dirfd);
    return rc;
}

/* Copies regular file `src` (never following a final link: a link, FIFO or
 * device is InvalidInput, a directory IsADirectory) into the open `out` at
 * its offset 0. Bytes copied, or -1; `*mode_out` the source's permission
 * bits. */
int64_t pion_fs_std_copy_into(const char *src, int32_t slen, int64_t out, int64_t *mode_out,
                              char *err_buf, int32_t err_cap) {
    if (!check_path(src, slen, err_buf, err_cap)) return -1;
    if (out < 0) {
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, "copy: destination is closed");
        return -1;
    }
    int in = open(src, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    if (in < 0) {
        set_errno_err(err_buf, err_cap, "copy: open source failed", errno);
        return -1;
    }
    struct stat sst;
    if (fstat(in, &sst) != 0) {
        set_errno_err(err_buf, err_cap, "copy: fstat source failed", errno);
        close(in);
        return -1;
    }
    if (!S_ISREG(sst.st_mode)) {
        set_err(err_buf, err_cap, S_ISDIR(sst.st_mode) ? PION_IOERR_IS_A_DIRECTORY : PION_IOERR_INVALID_INPUT,
                "copy: source is not a regular file");
        close(in);
        return -1;
    }
    int fl = fcntl(in, F_GETFL);
    if (fl >= 0) (void)fcntl(in, F_SETFL, fl & ~O_NONBLOCK);
    *mode_out = (int64_t)(sst.st_mode & 07777);
    int64_t n = copy_data(in, (int)out, &sst, err_buf, err_cap);
    close(in);
    return n;
}

/* ---- copy_all ----------------------------------------------------------- */

#define FS_CP_MAX_DEPTH 4096

typedef struct {
    dev_t dst_dev; /* the destination root directory, never copied into itself */
    ino_t dst_ino;
    int have_dst;
} CopyCtx;

static int copy_entry(int sfd, const char *name, int dfd, const char *dname, int depth, CopyCtx *cx,
                      char *err_buf, int32_t err_cap);

static int name_cmp(const void *a, const void *b) {
    return strcmp(*(char *const *)a, *(char *const *)b);
}

/* Names of the directory open at `fd` (not consumed), `.`/`..` dropped and
 * sorted, as a malloc'd NULL-terminated array; NULL on error. */
static char **list_names(int fd, char *err_buf, int32_t err_cap) {
    int dup_fd = fcntl(fd, F_DUPFD_CLOEXEC, 0);
    if (dup_fd < 0) {
        set_errno_err(err_buf, err_cap, "dup failed", errno);
        return NULL;
    }
    DIR *d = fdopendir(dup_fd);
    if (!d) {
        int e = errno;
        close(dup_fd);
        set_errno_err(err_buf, err_cap, "opendir failed", e);
        return NULL;
    }
    rewinddir(d);
    size_t cap = 16, n = 0;
    char **names = (char **)malloc(cap * sizeof(char *));
    int fail = names ? 0 : ENOMEM;
    while (!fail) {
        errno = 0;
        struct dirent *de = readdir(d);
        if (!de) {
            if (errno != 0) fail = errno;
            break;
        }
        const char *nm = de->d_name;
        if (nm[0] == '.' && (nm[1] == '\0' || (nm[1] == '.' && nm[2] == '\0'))) continue;
        if (n + 1 >= cap) {
            char **nn = (char **)realloc(names, cap * 2 * sizeof(char *));
            if (!nn) {
                fail = ENOMEM;
                break;
            }
            names = nn;
            cap *= 2;
        }
        names[n] = canon_strdup(nm);
        if (!names[n]) {
            fail = ENOMEM;
            break;
        }
        n++;
    }
    closedir(d);
    if (fail) {
        if (names) {
            for (size_t i = 0; i < n; i++) free(names[i]);
            free(names);
        }
        set_errno_err(err_buf, err_cap, "readdir failed", fail);
        return NULL;
    }
    names[n] = NULL;
    /* Byte-wise name order (as `read_dir`, Go `CopyFS`): the copy order, and
     * so what is already copied when an entry fails, is deterministic. */
    qsort(names, n, sizeof(char *), name_cmp);
    return names;
}

static void free_names(char **names) {
    for (size_t i = 0; names[i]; i++) free(names[i]);
    free(names);
}

/* Copies the entries of directory `sfd` into directory `dfd`. */
static int copy_dir_contents(int sfd, int dfd, int depth, CopyCtx *cx, char *err_buf, int32_t err_cap) {
    char **names = list_names(sfd, err_buf, err_cap);
    if (!names) return -1;
    int rc = 0;
    for (size_t i = 0; names[i] && rc == 0; i++) {
        rc = copy_entry(sfd, names[i], dfd, names[i], depth, cx, err_buf, err_cap);
    }
    free_names(names);
    return rc;
}

/* Copies regular file `name` (already open as `in`, stat `st`) to a new
 * file `name` in `dfd`; the partial copy is removed on failure. */
static int copy_reg_at(int in, const struct stat *st, int dfd, const char *name, char *err_buf, int32_t err_cap) {
    mode_t perm = st->st_mode & 07777;
    /* No fclonefileat here: it follows a symlink at the destination name
     * (even a dangling one) and would create the file wherever it points.
     * The file is created O_EXCL | O_NOFOLLOW and filled instead. */
    int out;
    do {
        out = openat(dfd, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
    } while (out < 0 && errno == EINTR);
    if (out < 0) {
        set_entry_err(err_buf, err_cap, "create failed", name, errno);
        return -1;
    }
    int ok = copy_data(in, out, st, err_buf, err_cap) >= 0;
    if (ok && fchmod(out, perm) != 0) {
        set_entry_err(err_buf, err_cap, "fchmod failed", name, errno);
        ok = 0;
    }
    if (close(out) != 0 && ok && errno != EINTR) {
        set_entry_err(err_buf, err_cap, "close failed", name, errno);
        ok = 0;
    }
    if (!ok) {
        (void)unlinkat(dfd, name, 0);
        return -1;
    }
    return 0;
}

/* Copies entry `name` of directory `sfd` to `dname` in directory `dfd`,
 * never following a symlink on either side: the entry is classified with
 * `fstatat(AT_SYMLINK_NOFOLLOW)` and then opened with `O_NOFOLLOW`; when
 * it changed in between (a directory swapped for a link: `ELOOP` /
 * `ENOTDIR`), it is classified again. An entry below the top that vanished
 * is skipped.
 * 0 ok, -1 error. */
static int copy_entry(int sfd, const char *name, int dfd, const char *dname, int depth, CopyCtx *cx,
                      char *err_buf, int32_t err_cap) {
    for (int attempt = 0; attempt < 8; attempt++) {
        struct stat st;
        if (fstatat(sfd, name, &st, AT_SYMLINK_NOFOLLOW) != 0) {
            if (errno == ENOENT && depth > 0) return 0;
            set_entry_err(err_buf, err_cap, "lstat failed", name, errno);
            return -1;
        }
        if (pion_fs_std_copy_hook) pion_fs_std_copy_hook(sfd, name);
        if (S_ISLNK(st.st_mode)) {
            char *target = readlink_at(sfd, name);
            if (!target) {
                if (errno == ENOENT && depth > 0) return 0;
                if (errno == EINVAL) continue; /* no longer a link */
                set_entry_err(err_buf, err_cap, "readlink failed", name, errno);
                return -1;
            }
            int rc = symlinkat(target, dfd, dname);
            int e = errno;
            free(target);
            if (rc != 0) {
                set_entry_err(err_buf, err_cap, "symlink failed", dname, e);
                return -1;
            }
            return 0;
        }
        if (S_ISDIR(st.st_mode)) {
            int cfd = openat(sfd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
            if (cfd < 0) {
                if (errno == ENOENT && depth > 0) return 0;
                if (errno == ENOTDIR || errno == ELOOP) continue; /* replaced meanwhile */
                set_entry_err(err_buf, err_cap, "open failed", name, errno);
                return -1;
            }
            struct stat cst;
            if (fstat(cfd, &cst) != 0) {
                set_entry_err(err_buf, err_cap, "fstat failed", name, errno);
                close(cfd);
                return -1;
            }
            if (cx->have_dst && cst.st_dev == cx->dst_dev && cst.st_ino == cx->dst_ino) {
                close(cfd);
                set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, "the destination is inside the source");
                return -1;
            }
            if (depth + 1 > FS_CP_MAX_DEPTH) {
                close(cfd);
                set_entry_err(err_buf, err_cap, "directory tree deeper than 4096 levels", name, ELOOP);
                return -1;
            }
            int created = mkdirat(dfd, dname, 0700) == 0;
            if (!created && errno != EEXIST) {
                set_entry_err(err_buf, err_cap, "mkdir failed", dname, errno);
                close(cfd);
                return -1;
            }
            int dcfd = openat(dfd, dname, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
            if (dcfd < 0) {
                int e = errno;
                /* Something else (a file, or a link we refuse to follow) is
                 * in the way: not a directory. */
                set_entry_err(err_buf, err_cap, "destination is not a directory", dname, e);
                if (e == ELOOP) pion_ioerr_tag(err_buf, err_cap, PION_IOERR_NOT_A_DIRECTORY, e);
                close(cfd);
                return -1;
            }
            if (!cx->have_dst) {
                /* The top-level entry: remember the destination root, never
                 * copied into itself, and refuse copying a directory onto itself. */
                struct stat dst_st;
                if (fstat(dcfd, &dst_st) != 0) {
                    set_entry_err(err_buf, err_cap, "fstat failed", dname, errno);
                    close(dcfd);
                    close(cfd);
                    return -1;
                }
                if (dst_st.st_dev == cst.st_dev && dst_st.st_ino == cst.st_ino) {
                    set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, "source and destination are the same directory");
                    close(dcfd);
                    close(cfd);
                    return -1;
                }
                cx->dst_dev = dst_st.st_dev;
                cx->dst_ino = dst_st.st_ino;
                cx->have_dst = 1;
            }
            int rc = copy_dir_contents(cfd, dcfd, depth + 1, cx, err_buf, err_cap);
            if (rc == 0 && created && fchmod(dcfd, cst.st_mode & 07777) != 0) {
                set_entry_err(err_buf, err_cap, "fchmod failed", dname, errno);
                rc = -1;
            }
            close(dcfd);
            close(cfd);
            return rc;
        }
        if (S_ISREG(st.st_mode)) {
            /* O_NONBLOCK: a FIFO swapped in after the check must not block the open. */
            int in = openat(sfd, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
            if (in < 0) {
                if (errno == ENOENT && depth > 0) return 0;
                if (errno == ELOOP) continue;
                set_entry_err(err_buf, err_cap, "open failed", name, errno);
                return -1;
            }
            struct stat ist;
            if (fstat(in, &ist) != 0) {
                set_entry_err(err_buf, err_cap, "fstat failed", name, errno);
                close(in);
                return -1;
            }
            if (!S_ISREG(ist.st_mode)) {
                close(in);
                continue;
            }
            int fl = fcntl(in, F_GETFL);
            if (fl >= 0) (void)fcntl(in, F_SETFL, fl & ~O_NONBLOCK);
            int rc = copy_reg_at(in, &ist, dfd, dname, err_buf, err_cap);
            close(in);
            return rc;
        }
        set_entry_err(err_buf, err_cap, "not a regular file, directory or symbolic link", name, EINVAL);
        return -1;
    }
    set_entry_err(err_buf, err_cap, "the entry keeps changing", name, EAGAIN);
    return -1;
}

/* Copies `src` (any entry; a symlink is copied as a link) to `dst` (Go
 * `os.CopyFS`, `cp -pPR`): an existing directory at `dst` is merged into,
 * existing non-directories are never overwritten (`EEXIST`), a link at
 * `dst` is not followed. 0 ok, -1 error. The caller has already refused
 * `dst` equal to `src` (file identity) or inside it (canonical paths); this
 * re-checks by device / inode while walking. */
int32_t pion_fs_std_copy_all(const char *src, int32_t slen, const char *dst, int32_t dlen,
                             char *err_buf, int32_t err_cap) {
    if (!check_path(src, slen, err_buf, err_cap) || !check_path(dst, dlen, err_buf, err_cap)) return -1;
    CopyCtx cx;
    memset(&cx, 0, sizeof cx);
    /* Treat both as entries of their parent directories. */
    const char *sbase = NULL, *dbase = NULL;
    char *sdir = split_dir(src, &sbase);
    char *ddir = split_dir(dst, &dbase);
    int32_t rc = -1;
    int spfd = -1, dpfd = -1;
    if (!sdir || !ddir) {
        set_err(err_buf, err_cap, PION_IOERR_OUT_OF_MEMORY, "out of memory");
        goto done;
    }
    spfd = open(sdir, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (spfd < 0) {
        set_errno_err(err_buf, err_cap, "open source directory failed", errno);
        goto done;
    }
    dpfd = open(ddir, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (dpfd < 0) {
        set_errno_err(err_buf, err_cap, "open destination directory failed", errno);
        goto done;
    }
    /* The top-level entry is copied exactly like every entry below it:
     * classified without following, the source opened before anything is
     * created, a link at `dst` never followed. */
    rc = copy_entry(spfd, sbase, dpfd, dbase, 0, &cx, err_buf, err_cap) == 0 ? 0 : -1;
done:
    if (spfd >= 0) close(spfd);
    if (dpfd >= 0) close(dpfd);
    free(sdir);
    free(ddir);
    return rc;
}

/* Directory operations receive validated single components from dir.pion.
 * Only the initial open (parent == -1) accepts a path. */
int64_t pion_fs_dir_open(int64_t parent, const char *name, int32_t len, char *err, int32_t cap) {
    if (!check_path(name, len, err, cap)) return -1;
    int base = parent < 0 ? AT_FDCWD : (int)parent;
    int fd;
    do {
        fd = openat(base, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    } while (fd < 0 && errno == EINTR);
    if (fd < 0) {
        int e = errno;
        /* Linux may report ENOTDIR for a link. Only refine a failed open. */
        struct stat st;
        if (e == ENOTDIR && fstatat(base, name, &st, AT_SYMLINK_NOFOLLOW) == 0 && S_ISLNK(st.st_mode))
            e = ELOOP;
        set_errno_err(err, cap, "open directory failed", e);
    }
    return fd;
}

int32_t pion_fs_dir_close(int64_t h, char *err, int32_t cap) {
    return pion_fs_std_close(h, 0, err, cap);
}

int32_t pion_fs_dir_stat(int64_t h, const char *name, int32_t kind, int64_t *out, char *err, int32_t cap) {
    if (!kind) return pion_fs_std_fstat(h, out, err, cap);
    struct stat st;
    if (fstatat((int)h, name, &st, (kind & ~FS_DIR_STAT_TRY) == 1 ? 0 : AT_SYMLINK_NOFOLLOW) != 0) {
        int e = errno;
        if ((kind & FS_DIR_STAT_TRY) && e == ENOENT) return FS_STAT_MISSING;
        set_errno_err(err, cap, "fstatat failed", e);
        return -1;
    }
    fill_meta(&st, out);
    return 0;
}

int32_t pion_fs_dir_sync(int64_t h, char *err, int32_t cap) {
    return pion_fs_std_sync(h, err, cap);
}

int32_t pion_fs_dir_set_permissions(int64_t h, int64_t mode, char *err, int32_t cap) {
    if (mode < 0 || mode > 07777) {
        set_err(err, cap, PION_IOERR_INVALID_INPUT, "mode must be within 0..0o7777");
        return -1;
    }
    return pion_fs_std_fchmod(h, (int32_t)mode, err, cap);
}

int32_t pion_fs_dir_create_dir(int64_t h, const char *name, int64_t mode, char *err, int32_t cap) {
    if (mode < 0 || mode > 07777) {
        set_err(err, cap, PION_IOERR_INVALID_INPUT, "mode must be within 0..0o7777");
        return -1;
    }
    if (mkdirat((int)h, name, (mode_t)mode) == 0) return 0;
    set_errno_err(err, cap, "mkdirat failed", errno);
    return -1;
}

int32_t pion_fs_dir_remove_file(int64_t h, const char *name, char *err, int32_t cap) {
    if (unlinkat((int)h, name, 0) == 0) return 0;
    set_errno_err(err, cap, "unlinkat failed", errno);
    return -1;
}

int32_t pion_fs_dir_remove_dir(int64_t h, const char *name, char *err, int32_t cap) {
    if (unlinkat((int)h, name, AT_REMOVEDIR) == 0) return 0;
    set_errno_err(err, cap, "unlinkat failed", errno);
    return -1;
}

int32_t pion_fs_dir_utimes_now(int64_t h, const char *name, char *err, int32_t cap) {
    if (utimensat((int)h, name, NULL, AT_SYMLINK_NOFOLLOW) == 0) return 0;
    set_errno_err(err, cap, "utimensat failed", errno);
    return -1;
}

int32_t pion_fs_dir_rename(int64_t h, const char *name, int64_t dst, const char *to, char *err, int32_t cap) {
    if (renameat((int)h, name, (int)dst, to) == 0) return 0;
    set_errno_err(err, cap, "renameat failed", errno);
    return -1;
}

int32_t pion_fs_dir_hard_link(int64_t h, const char *name, int64_t dst, const char *to, char *err, int32_t cap) {
    if (linkat((int)h, name, (int)dst, to, 0) == 0) return 0;
    set_errno_err(err, cap, "linkat failed", errno);
    return -1;
}

/* ---- owner-only permissions -------------------------------------------- */

static int32_t check_stat_owner_only(const struct stat *st, char *err_buf, int32_t err_cap) {
    if (st->st_uid != geteuid()) {
        set_err(err_buf, err_cap, PION_IOERR_PERMISSION_DENIED, "owner is not the current user");
        return -1;
    }
    if ((st->st_mode & 0077) != 0) {
        char msg[128];
        snprintf(msg, sizeof(msg), "permissions are too open (0%03o)", (unsigned)(st->st_mode & 0777));
        set_err(err_buf, err_cap, PION_IOERR_PERMISSION_DENIED, msg);
        return -1;
    }
    return 0;
}

int32_t pion_fs_std_fcheck_owner_only(int64_t h, char *err_buf, int32_t err_cap) {
    if (h < 0) {
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, "file_check_owner_only: file is closed");
        return -1;
    }
    struct stat st;
    if (fstat((int)h, &st) != 0) {
        set_errno_err(err_buf, err_cap, "fstat failed", errno);
        return -1;
    }
    return check_stat_owner_only(&st, err_buf, err_cap);
}

int32_t pion_fs_std_check_owner_only(const char *path, int32_t len, char *err_buf, int32_t err_cap) {
    if (!check_path(path, len, err_buf, err_cap)) return -1;
    struct stat st;
    if (lstat(path, &st) != 0) {
        set_errno_err(err_buf, err_cap, "lstat failed", errno);
        return -1;
    }
    if (S_ISLNK(st.st_mode)) {
        set_err(err_buf, err_cap, PION_IOERR_FILESYSTEM_LOOP, "check_owner_only refused a symlink");
        return -1;
    }
    return check_stat_owner_only(&st, err_buf, err_cap);
}
