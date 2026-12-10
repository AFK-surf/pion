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
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>

#include "pion_ioerr.h"

#ifdef __APPLE__
#include <copyfile.h>
#include <sys/clonefile.h>
#endif
#ifdef __linux__
#include <sys/syscall.h>
#endif

/* Open flags (mirrors `fs.pion`). */
#define FS_O_READ 1
#define FS_O_WRITE 2
#define FS_O_APPEND 4
#define FS_O_TRUNC 8
#define FS_O_CREATE 16
#define FS_O_CREATE_NEW 32

/* Kinds (mirrors `FileKind` order). */
#define FS_K_FILE 0
#define FS_K_DIR 1
#define FS_K_LINK 2
#define FS_K_OTHER 3

/* An error that did not come from the OS (code 0), of kind `kind`. */
static void set_err(char *buf, int32_t cap, int32_t kind, const char *msg) {
    pion_ioerr_set(buf, cap, kind, 0, msg);
}

/* `<ctx>: <strerror(err)>` of kind `kind` with code `err`. */
static void set_errno_err_kind(char *buf, int32_t cap, int32_t kind, const char *ctx, int err) {
    char *m = pion_ioerr_tag(buf, cap, kind, err);
    if (!m) return;
    snprintf(m, (size_t)(cap - PION_IOERR_HDR), "%s: %s", ctx, strerror(err));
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
int64_t pion_fs_std_open(const char *path, int32_t len, int32_t flags, int32_t mode,
                         char *err_buf, int32_t err_cap) {
    if (!check_path(path, len, err_buf, err_cap)) return -1;
    int rd = (flags & FS_O_READ) != 0;
    int wr = (flags & (FS_O_WRITE | FS_O_APPEND)) != 0;
    int of = O_CLOEXEC;
    if (rd && wr) of |= O_RDWR;
    else if (wr) of |= O_WRONLY;
    else of |= O_RDONLY;
    if (flags & FS_O_APPEND) of |= O_APPEND;
    if (flags & FS_O_TRUNC) of |= O_TRUNC;
    if (flags & FS_O_CREATE_NEW) of |= O_CREAT | O_EXCL;
    else if (flags & FS_O_CREATE) of |= O_CREAT;
    int fd;
    do {
        fd = open(path, of, (mode_t)(mode & 07777));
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

int32_t pion_fs_std_close(int64_t h, char *err_buf, int32_t err_cap) {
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

/* `out` (8 x int64): kind, size, mode bits, mtime ms, dev, ino, nlink, 0. */
static void fill_meta(const struct stat *st, int64_t *out) {
    int k = FS_K_OTHER;
    if (S_ISREG(st->st_mode)) k = FS_K_FILE;
    else if (S_ISDIR(st->st_mode)) k = FS_K_DIR;
    else if (S_ISLNK(st->st_mode)) k = FS_K_LINK;
    out[0] = k;
    out[1] = (int64_t)st->st_size;
    out[2] = (int64_t)(st->st_mode & 07777);
#ifdef __APPLE__
    out[3] = (int64_t)st->st_mtimespec.tv_sec * 1000 + (int64_t)(st->st_mtimespec.tv_nsec / 1000000);
#else
    out[3] = (int64_t)st->st_mtim.tv_sec * 1000 + (int64_t)(st->st_mtim.tv_nsec / 1000000);
#endif
    out[4] = (int64_t)st->st_dev;
    out[5] = (int64_t)st->st_ino;
    out[6] = (int64_t)st->st_nlink;
    out[7] = 0;
}

/* 0 ok, 1 path does not exist (ENOENT / ENOTDIR), -1 other error. */
int32_t pion_fs_std_stat(const char *path, int32_t len, int32_t follow, int64_t *out,
                         char *err_buf, int32_t err_cap) {
    if (!check_path(path, len, err_buf, err_cap)) return -1;
    struct stat st;
    int rc = follow ? stat(path, &st) : lstat(path, &st);
    if (rc != 0) {
        int e = errno;
        set_errno_err(err_buf, err_cap, follow ? "stat failed" : "lstat failed", e);
        return (e == ENOENT || e == ENOTDIR) ? 1 : -1;
    }
    fill_meta(&st, out);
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

typedef struct {
    char *name;
    int kind;
} DirEnt;

static int dirent_cmp(const void *a, const void *b) {
    return strcmp(((const DirEnt *)a)->name, ((const DirEnt *)b)->name);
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
    if (S_ISREG(st.st_mode)) return FS_K_FILE;
    if (S_ISDIR(st.st_mode)) return FS_K_DIR;
    if (S_ISLNK(st.st_mode)) return FS_K_LINK;
    return FS_K_OTHER;
}

/* Entries of `path` (no `.`/`..`), byte-wise sorted, packed as
 * `<kind byte '0'..'3'><name>\0` records into one malloc'd buffer; the
 * packed length goes to `len_out`. NULL on error. */
char *pion_fs_std_read_dir(const char *path, int32_t len, int64_t *len_out,
                           char *err_buf, int32_t err_cap) {
    if (!check_path(path, len, err_buf, err_cap)) return NULL;
    int fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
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
    size_t cap = 32, n = 0, bytes = 1;
    DirEnt *ents = (DirEnt *)malloc(cap * sizeof(DirEnt));
    int fail = ents ? 0 : ENOMEM;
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
        if (n == cap) {
            DirEnt *ne = (DirEnt *)realloc(ents, cap * 2 * sizeof(DirEnt));
            if (!ne) {
                fail = ENOMEM;
                break;
            }
            ents = ne;
            cap *= 2;
        }
        size_t nl = strlen(nm);
        ents[n].name = (char *)malloc(nl + 1);
        if (!ents[n].name) {
            fail = ENOMEM;
            break;
        }
        memcpy(ents[n].name, nm, nl + 1);
        ents[n].kind = kind_of_dtype(dirfd(d), nm, de->d_type);
        bytes += nl + 2;
        n++;
    }
    closedir(d);
    char *out = NULL;
    if (!fail) {
        qsort(ents, n, sizeof(DirEnt), dirent_cmp);
        out = (char *)malloc(bytes);
        if (!out) fail = ENOMEM;
    }
    size_t pos = 0;
    for (size_t i = 0; i < n; i++) {
        if (out) {
            size_t nl = strlen(ents[i].name);
            out[pos++] = (char)('0' + ents[i].kind);
            memcpy(out + pos, ents[i].name, nl + 1);
            pos += nl + 1;
        }
        free(ents[i].name);
    }
    free(ents);
    if (fail) {
        free(out);
        set_errno_err(err_buf, err_cap, "readdir failed", fail);
        return NULL;
    }
    *len_out = (int64_t)pos;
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
        set_errno_err(err_buf, err_cap, "remove_all: opendir failed", e);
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
                    set_errno_err(err_buf, err_cap, "remove_all: readdir failed", e);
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
            set_entry_err(err_buf, err_cap, "remove_all: unlink failed", nm, errno);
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
        set_entry_err(err_buf, err_cap, "remove_all: open failed", nm, e);
        return -1;
    }
    if (depth + 1 > FS_RM_MAX_DEPTH) {
        close(cfd);
        set_entry_err(err_buf, err_cap, "remove_all: directory tree deeper than 4096 levels", nm, ELOOP);
        return -1;
    }
    if (remove_dir_contents(cfd, depth + 1, err_buf, err_cap) != 0) return -1;
    if (unlinkat(pfd, nm, AT_REMOVEDIR) != 0 && errno != ENOENT) {
        set_entry_err(err_buf, err_cap, "remove_all: rmdir failed", nm, errno);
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
        set_errno_err(err_buf, err_cap, "remove_all: lstat failed", errno);
        return -1;
    }
    if (!S_ISDIR(st.st_mode)) {
        if (unlink(path) == 0 || errno == ENOENT) return 0;
        set_errno_err(err_buf, err_cap, "remove_all: unlink failed", errno);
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
        set_errno_err(err_buf, err_cap, "remove_all: open failed", e);
        return -1;
    }
    if (remove_dir_contents(fd, 0, err_buf, err_cap) != 0) return -1;
    if (rmdir(path) != 0 && errno != ENOENT) {
        set_errno_err(err_buf, err_cap, "remove_all: rmdir failed", errno);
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
            if (m < 0) {
                if (errno == EINTR) continue;
                set_errno_err(err_buf, err_cap, "copy: write failed", errno);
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

/* Copies the contents and permission bits of regular file `src` to `dst`
 * (created or truncated). Bytes copied, or -1. macOS tries `fclonefileat`
 * (APFS copy-on-write) when `dst` does not exist yet, Linux
 * `copy_file_range`; both fall back to a read/write loop. */
int64_t pion_fs_std_copy_file(const char *src, int32_t slen, const char *dst, int32_t dlen,
                              char *err_buf, int32_t err_cap) {
    if (!check_path(src, slen, err_buf, err_cap) || !check_path(dst, dlen, err_buf, err_cap)) return -1;
    int in = open(src, O_RDONLY | O_CLOEXEC);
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
    int64_t total = -2;
#ifdef __APPLE__
    if (fcopyfile(in, out, NULL, COPYFILE_DATA) == 0) {
        total = (int64_t)sst.st_size;
    } else if (errno == ENOTSUP || errno == EINVAL) {
        /* Not supported here: start the read/write loop from scratch. */
        if (lseek(in, 0, SEEK_SET) < 0 || lseek(out, 0, SEEK_SET) < 0 || ftruncate(out, 0) != 0) {
            set_errno_err(err_buf, err_cap, "copy: rewind after fcopyfile failed", errno);
            close(in);
            close(out);
            return -1;
        }
    } else {
        set_errno_err(err_buf, err_cap, "copy: fcopyfile failed", errno);
        close(in);
        close(out);
        return -1;
    }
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
                close(in);
                close(out);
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
    close(in);
    if (close(out) != 0 && total >= 0 && errno != EINTR) {
        set_errno_err(err_buf, err_cap, "copy: close destination failed", errno);
        return -1;
    }
    return total;
}

/* ---- temp / random / canonical path ------------------------------------ */

/* malloc'd temporary directory: `$TMPDIR` (trailing `/` removed) or `/tmp`
 * (`/data/local/tmp` on Android). */
char *pion_fs_std_temp_dir(void) {
    const char *t = getenv("TMPDIR");
    if (!t || !*t) {
#ifdef __ANDROID__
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
int32_t pion_fs_std_lock(int64_t h, int32_t shared, int32_t nonblock, char *err_buf, int32_t err_cap) {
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

int32_t pion_fs_std_unlock(int64_t h, char *err_buf, int32_t err_cap) {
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

/* `symlink(target, link)`; the target is stored verbatim. */
int32_t pion_fs_std_symlink(const char *target, int32_t tlen, const char *link, int32_t llen,
                            char *err_buf, int32_t err_cap) {
    if (!check_path(target, tlen, err_buf, err_cap) || !check_path(link, llen, err_buf, err_cap)) return -1;
    if (symlink(target, link) != 0) {
        set_errno_err(err_buf, err_cap, "symlink failed", errno);
        return -1;
    }
    return 0;
}
