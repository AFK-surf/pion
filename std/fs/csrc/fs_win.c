/* std/fs Windows glue (MSVC, MinGW-w64 and arm64 Windows; kernel32 + CRT
 * only): streaming file handles, structured metadata, directories,
 * handle-held recursive removal, file copy, temporary names, path
 * canonicalization and advisory file locks. Linked only into programs that
 * import `fs` (`[link.windows] c_sources`).
 *
 * Paths are strict UTF-8 converted to UTF-16 (the std/os rules: empty paths,
 * embedded NUL and invalid UTF-8 are refused); paths of 248+ UTF-16 units are
 * made absolute and given the `\\?\` (`\\?\UNC\`) prefix so they work past
 * `MAX_PATH` without a long-path manifest. Handles are never inheritable.
 * Every fallible call fills `err_buf`, an std/ioerr error record
 * (`pion_ioerr.h`): the `ErrorKind` (mapped from the Win32 error), the raw
 * `GetLastError()` value and a UTF-8 message. */
#ifdef _WIN32

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef _CRT_RAND_S
#define _CRT_RAND_S
#endif
#include <windows.h>

#include <limits.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>

#include "pion_ioerr.h"

#define FS_O_READ 1
#define FS_O_WRITE 2
#define FS_O_APPEND 4
#define FS_O_TRUNC 8
#define FS_O_CREATE 16
#define FS_O_CREATE_NEW 32

#define FS_K_FILE 0
#define FS_K_DIR 1
#define FS_K_LINK 2
#define FS_K_OTHER 3

#ifndef IO_REPARSE_TAG_SYMLINK
#define IO_REPARSE_TAG_SYMLINK 0xA000000CL
#endif
#ifndef IO_REPARSE_TAG_MOUNT_POINT
#define IO_REPARSE_TAG_MOUNT_POINT 0xA0000003L
#endif
#ifndef ERROR_CANT_RESOLVE_FILENAME
#define ERROR_CANT_RESOLVE_FILENAME 1921
#endif
#ifndef WC_ERR_INVALID_CHARS
#define WC_ERR_INVALID_CHARS 0x80
#endif

/* FILE_DISPOSITION_INFO_EX (Windows 10 1607+); spelled out because older
 * MinGW-w64 headers lack it. */
#define FS_FILE_DISPOSITION_INFO_EX_CLASS 21
#define FS_DISP_DELETE 0x1
#define FS_DISP_POSIX_SEMANTICS 0x2
#define FS_DISP_IGNORE_READONLY 0x10
typedef struct {
    DWORD Flags;
} FsDispositionInfoEx;

/* An error that did not come from the OS (code 0), of kind `kind`. */
static void set_err(char *buf, int32_t cap, int32_t kind, const char *msg) {
    pion_ioerr_set(buf, cap, kind, 0, msg);
}

/* `<ctx> (winerr=N): <FormatMessageW text>`, the kind mapped from `err`. */
static void set_win_err(char *rec, int32_t cap, const char *ctx, DWORD err) {
    char *buf = pion_ioerr_tag(rec, cap, pion_ioerr_kind_from_win32((uint32_t)err), (int64_t)err);
    if (!buf) return;
    cap -= PION_IOERR_HDR;
    WCHAR wmsg[256];
    DWORD n = FormatMessageW(
        FORMAT_MESSAGE_FROM_SYSTEM | FORMAT_MESSAGE_IGNORE_INSERTS,
        NULL, err, 0, wmsg, (DWORD)(sizeof(wmsg) / sizeof(wmsg[0])), NULL);
    while (n > 0 && (wmsg[n - 1] == L'\r' || wmsg[n - 1] == L'\n' || wmsg[n - 1] == L' ')) {
        wmsg[--n] = L'\0';
    }
    char umsg[512];
    if (n > 0 && WideCharToMultiByte(CP_UTF8, 0, wmsg, -1, umsg, (int)sizeof(umsg), NULL, NULL) > 0) {
        snprintf(buf, (size_t)cap, "%s (winerr=%lu): %s", ctx, (unsigned long)err, umsg);
    } else {
        snprintf(buf, (size_t)cap, "%s (winerr=%lu)", ctx, (unsigned long)err);
    }
}

/* Whether `wp` names an existing directory (following links). */
static int wpath_is_dir(const WCHAR *wp) {
    DWORD a = GetFileAttributesW(wp);
    return a != INVALID_FILE_ATTRIBUTES && (a & FILE_ATTRIBUTE_DIRECTORY);
}

/* Why ERROR_PATH_NOT_FOUND for `wp`, as POSIX would say it: looks at the
 * nearest existing ancestor. A file (or a link to one) there is ENOTDIR
 * (`f\x`), a link that loops is ELOOP (`loop\x`); a missing one, or a
 * dangling link, leaves ENOENT. Returns the kind, or -1 to keep NotFound. */
static int32_t wpath_not_found_kind(const WCHAR *wp) {
    size_t n = wcslen(wp);
    WCHAR *tmp = (WCHAR *)malloc((n + 1) * sizeof(WCHAR));
    if (!tmp) return -1;
    memcpy(tmp, wp, (n + 1) * sizeof(WCHAR));
    int32_t kind = -1;
    while (n > 0) {
        while (n > 0 && tmp[n - 1] != L'\\' && tmp[n - 1] != L'/') n--;
        while (n > 0 && (tmp[n - 1] == L'\\' || tmp[n - 1] == L'/')) n--;
        if (n == 0) break;
        tmp[n] = L'\0';
        DWORD a = GetFileAttributesW(tmp);
        if (a == INVALID_FILE_ATTRIBUTES) continue;
        if (a & FILE_ATTRIBUTE_REPARSE_POINT) {
            /* A link: what counts is its target. */
            HANDLE h = CreateFileW(tmp, FILE_READ_ATTRIBUTES,
                                   FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL,
                                   OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, NULL);
            if (h == INVALID_HANDLE_VALUE) {
                if (GetLastError() == ERROR_CANT_RESOLVE_FILENAME) kind = PION_IOERR_FILESYSTEM_LOOP;
                break;
            }
            FILE_ATTRIBUTE_TAG_INFO ti;
            if (GetFileInformationByHandleEx(h, FileAttributeTagInfo, &ti, sizeof ti) &&
                !(ti.FileAttributes & FILE_ATTRIBUTE_DIRECTORY)) {
                kind = PION_IOERR_NOT_A_DIRECTORY;
            }
            CloseHandle(h);
            break;
        }
        if (!(a & FILE_ATTRIBUTE_DIRECTORY)) kind = PION_IOERR_NOT_A_DIRECTORY;
        break;
    }
    free(tmp);
    return kind;
}

/* After ERROR_PATH_NOT_FOUND for `wp`: retag as POSIX would (see above). */
static void fix_below_file(char *rec, int32_t cap, const WCHAR *wp, DWORD e) {
    if (e != ERROR_PATH_NOT_FOUND) return;
    int32_t k = wpath_not_found_kind(wp);
    if (k >= 0) pion_ioerr_tag(rec, cap, k, (int64_t)e);
}

static int is_not_found(DWORD e) {
    return e == ERROR_FILE_NOT_FOUND || e == ERROR_PATH_NOT_FOUND;
}

/* Strict UTF-8 -> malloc'd UTF-16 (NULL on invalid UTF-8 or OOM). */
static WCHAR *utf8_to_wide(const char *s) {
    int n = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, s, -1, NULL, 0);
    if (n <= 0) return NULL;
    WCHAR *w = (WCHAR *)malloc((size_t)n * sizeof(WCHAR));
    if (!w) return NULL;
    if (MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, s, -1, w, n) != n) {
        free(w);
        return NULL;
    }
    return w;
}

/* UTF-16 -> malloc'd UTF-8 (unpaired surrogates become U+FFFD). */
static char *wide_to_utf8(const WCHAR *w) {
    int n = WideCharToMultiByte(CP_UTF8, 0, w, -1, NULL, 0, NULL, NULL);
    if (n <= 0) return NULL;
    char *s = (char *)malloc((size_t)n);
    if (!s) return NULL;
    if (WideCharToMultiByte(CP_UTF8, 0, w, -1, s, n, NULL, NULL) != n) {
        free(s);
        return NULL;
    }
    return s;
}

/* Long-path form of `w` (consumed): unchanged below 248 units (unless
 * `force`) or when already `\\?\`-prefixed, else the absolute
 * `\\?\C:\...` / `\\?\UNC\...`. */
static WCHAR *long_path_ex(WCHAR *w, int force) {
    size_t n = wcslen(w);
    if ((n < 248 && !force) || wcsncmp(w, L"\\\\?\\", 4) == 0) return w;
    DWORD need = GetFullPathNameW(w, 0, NULL, NULL);
    if (need == 0) return w;
    WCHAR *full = (WCHAR *)malloc((size_t)need * sizeof(WCHAR));
    if (!full) return w;
    DWORD got = GetFullPathNameW(w, need, full, NULL);
    if (got == 0 || got >= need) {
        free(full);
        return w;
    }
    int unc = full[0] == L'\\' && full[1] == L'\\';
    size_t plen = unc ? 8 : 4;
    size_t rest = unc ? (size_t)got - 2 : (size_t)got;
    WCHAR *out = (WCHAR *)malloc((plen + rest + 1) * sizeof(WCHAR));
    if (!out) {
        free(full);
        return w;
    }
    memcpy(out, unc ? L"\\\\?\\UNC\\" : L"\\\\?\\", plen * sizeof(WCHAR));
    memcpy(out + plen, full + (unc ? 2 : 0), rest * sizeof(WCHAR));
    out[plen + rest] = L'\0';
    free(full);
    free(w);
    return out;
}

static WCHAR *long_path(WCHAR *w) {
    return long_path_ex(w, 0);
}

/* Validated, converted path, or NULL with `err_buf` set. */
static WCHAR *wpath(const char *s, int32_t len, char *err_buf, int32_t err_cap) {
    if (!s || len <= 0 || strlen(s) != (size_t)len) {
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, "path must be non-empty and NUL-free");
        return NULL;
    }
    WCHAR *w = utf8_to_wide(s);
    if (!w) {
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, "path is not valid UTF-8");
        return NULL;
    }
    return long_path(w);
}

int32_t pion_fs_std_is_windows(void) {
    return 1;
}

static HANDLE to_handle(int64_t h) {
    return (HANDLE)(uintptr_t)h;
}

/* ---- file handles ------------------------------------------------------ */

int64_t pion_fs_std_open(const char *path, int32_t len, int32_t flags, int32_t mode,
                         char *err_buf, int32_t err_cap) {
    WCHAR *wp = wpath(path, len, err_buf, err_cap);
    if (!wp) return -1;
    DWORD access = 0;
    if (flags & FS_O_READ) access |= GENERIC_READ;
    if (flags & FS_O_APPEND) access |= FILE_GENERIC_WRITE & ~(DWORD)FILE_WRITE_DATA;
    else if (flags & FS_O_WRITE) access |= GENERIC_WRITE;
    DWORD disp;
    if (flags & FS_O_CREATE_NEW) disp = CREATE_NEW;
    else if ((flags & FS_O_CREATE) && (flags & FS_O_TRUNC)) disp = CREATE_ALWAYS;
    else if (flags & FS_O_CREATE) disp = OPEN_ALWAYS;
    else if (flags & FS_O_TRUNC) disp = TRUNCATE_EXISTING;
    else disp = OPEN_EXISTING;
    DWORD attrs = FILE_FLAG_BACKUP_SEMANTICS;
    attrs |= (mode & 0200) ? FILE_ATTRIBUTE_NORMAL : FILE_ATTRIBUTE_READONLY;
    HANDLE h = CreateFileW(wp, access, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                           NULL, disp, attrs, NULL);
    if (h == INVALID_HANDLE_VALUE) {
        DWORD e = GetLastError();
        set_win_err(err_buf, err_cap, "CreateFileW failed", e);
        /* Writing to / creating over a directory is ERROR_ACCESS_DENIED or
         * (CREATE_ALWAYS) ERROR_FILE_EXISTS; POSIX says EISDIR. Only
         * `create_new` keeps "already exists", as O_EXCL does. */
        if ((flags & (FS_O_WRITE | FS_O_APPEND)) && !(flags & FS_O_CREATE_NEW) &&
            (e == ERROR_ACCESS_DENIED || e == ERROR_FILE_EXISTS || e == ERROR_ALREADY_EXISTS) &&
            wpath_is_dir(wp)) {
            pion_ioerr_tag(err_buf, err_cap, PION_IOERR_IS_A_DIRECTORY, (int64_t)e);
        }
        fix_below_file(err_buf, err_cap, wp, e);
        free(wp);
        if ((flags & FS_O_CREATE_NEW) && (e == ERROR_FILE_EXISTS || e == ERROR_ALREADY_EXISTS)) return -2;
        return -1;
    }
    free(wp);
    /* Backup semantics open directories too; for writing, POSIX says EISDIR. */
    FILE_ATTRIBUTE_TAG_INFO ti;
    if ((flags & (FS_O_WRITE | FS_O_APPEND)) &&
        GetFileInformationByHandleEx(h, FileAttributeTagInfo, &ti, sizeof ti) &&
        (ti.FileAttributes & FILE_ATTRIBUTE_DIRECTORY)) {
        CloseHandle(h);
        set_err(err_buf, err_cap, PION_IOERR_IS_A_DIRECTORY, "open failed: is a directory");
        return -1;
    }
    return (int64_t)(uintptr_t)h & INT64_MAX;
}

int32_t pion_fs_std_read(int64_t h, void *buf, int32_t max_bytes, char *err_buf, int32_t err_cap) {
    if (h < 0) {
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, "read: file is closed");
        return -1;
    }
    DWORD got = 0;
    if (!ReadFile(to_handle(h), buf, (DWORD)max_bytes, &got, NULL)) {
        DWORD e = GetLastError();
        if (e == ERROR_HANDLE_EOF || e == ERROR_BROKEN_PIPE) return 0;
        set_win_err(err_buf, err_cap, "ReadFile failed", e);
        /* A directory handle (backup semantics) cannot be read: EISDIR. */
        FILE_ATTRIBUTE_TAG_INFO ti;
        if (GetFileInformationByHandleEx(to_handle(h), FileAttributeTagInfo, &ti, sizeof ti) &&
            (ti.FileAttributes & FILE_ATTRIBUTE_DIRECTORY)) {
            pion_ioerr_tag(err_buf, err_cap, PION_IOERR_IS_A_DIRECTORY, (int64_t)e);
        }
        return -1;
    }
    return (int32_t)got;
}

int32_t pion_fs_std_write_all(int64_t h, const void *buf, int64_t len, char *err_buf, int32_t err_cap) {
    if (h < 0) {
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, "write: file is closed");
        return -1;
    }
    const char *p = (const char *)buf;
    int64_t done = 0;
    while (done < len) {
        int64_t rem = len - done;
        DWORD chunk = rem > (1 << 30) ? (DWORD)(1 << 30) : (DWORD)rem;
        DWORD put = 0;
        if (!WriteFile(to_handle(h), p + done, chunk, &put, NULL)) {
            set_win_err(err_buf, err_cap, "WriteFile failed", GetLastError());
            return -1;
        }
        if (put == 0) {
            set_err(err_buf, err_cap, PION_IOERR_OTHER, "WriteFile failed: wrote 0 bytes");
            return -1;
        }
        done += (int64_t)put;
    }
    return 0;
}

int64_t pion_fs_std_seek(int64_t h, int64_t off, int32_t whence, char *err_buf, int32_t err_cap) {
    if (h < 0) {
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, "seek: file is closed");
        return -1;
    }
    LARGE_INTEGER d, out;
    d.QuadPart = off;
    DWORD wh = whence == 0 ? FILE_BEGIN : (whence == 1 ? FILE_CURRENT : FILE_END);
    if (!SetFilePointerEx(to_handle(h), d, &out, wh)) {
        set_win_err(err_buf, err_cap, "SetFilePointerEx failed", GetLastError());
        return -1;
    }
    return (int64_t)out.QuadPart;
}

int32_t pion_fs_std_sync(int64_t h, char *err_buf, int32_t err_cap) {
    if (h < 0) {
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, "sync: file is closed");
        return -1;
    }
    if (!FlushFileBuffers(to_handle(h))) {
        set_win_err(err_buf, err_cap, "FlushFileBuffers failed", GetLastError());
        return -1;
    }
    return 0;
}

int32_t pion_fs_std_close(int64_t h, char *err_buf, int32_t err_cap) {
    if (h < 0) return 0;
    /* Windows may release the locks of a closed handle lazily: drop ours
     * first so the next holder gets it at once (ERROR_NOT_LOCKED is fine). */
    OVERLAPPED ov;
    memset(&ov, 0, sizeof ov);
    (void)UnlockFileEx(to_handle(h), 0, 1, 0, &ov);
    if (!CloseHandle(to_handle(h))) {
        set_win_err(err_buf, err_cap, "CloseHandle failed", GetLastError());
        return -1;
    }
    return 0;
}

int32_t pion_fs_std_set_len(int64_t h, int64_t size, char *err_buf, int32_t err_cap) {
    if (h < 0) {
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, "set_len: file is closed");
        return -1;
    }
    FILE_END_OF_FILE_INFO info;
    info.EndOfFile.QuadPart = size;
    if (!SetFileInformationByHandle(to_handle(h), FileEndOfFileInfo, &info, sizeof info)) {
        set_win_err(err_buf, err_cap, "SetFileInformationByHandle(EndOfFile) failed", GetLastError());
        return -1;
    }
    return 0;
}

/* ---- metadata ---------------------------------------------------------- */

static int64_t filetime_ms(FILETIME ft) {
    int64_t t = ((int64_t)ft.dwHighDateTime << 32) | (int64_t)ft.dwLowDateTime;
    return (t - 116444736000000000LL) / 10000;
}

static int is_link_tag(DWORD attrs, DWORD tag) {
    return (attrs & FILE_ATTRIBUTE_REPARSE_POINT) &&
           (tag == IO_REPARSE_TAG_SYMLINK || tag == IO_REPARSE_TAG_MOUNT_POINT);
}

static void fill_common(int64_t *out, DWORD attrs, DWORD tag, int64_t size, FILETIME mtime) {
    int k;
    if (is_link_tag(attrs, tag)) k = FS_K_LINK;
    else if (attrs & FILE_ATTRIBUTE_DIRECTORY) k = FS_K_DIR;
    else if (attrs & FILE_ATTRIBUTE_DEVICE) k = FS_K_OTHER;
    else k = FS_K_FILE;
    int ro = (attrs & FILE_ATTRIBUTE_READONLY) != 0;
    int64_t mode = ro ? 0444 : 0666;
    if (k == FS_K_DIR) mode |= 0111;
    out[0] = k;
    out[1] = k == FS_K_DIR ? 0 : size;
    out[2] = mode;
    out[3] = filetime_ms(mtime);
    out[4] = 0;
    out[5] = 0;
    out[6] = 1;
    out[7] = 0;
}

static int fill_from_handle(HANDLE h, int64_t *out, DWORD *err) {
    BY_HANDLE_FILE_INFORMATION bi;
    if (!GetFileInformationByHandle(h, &bi)) {
        DWORD ft = GetFileType(h);
        if (ft == FILE_TYPE_CHAR || ft == FILE_TYPE_PIPE) {
            FILETIME z = {0, 0};
            fill_common(out, FILE_ATTRIBUTE_DEVICE, 0, 0, z);
            out[3] = 0;
            return 1;
        }
        *err = GetLastError();
        return 0;
    }
    FILE_ATTRIBUTE_TAG_INFO ti;
    DWORD tag = 0;
    if ((bi.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) &&
        GetFileInformationByHandleEx(h, FileAttributeTagInfo, &ti, sizeof ti)) {
        tag = ti.ReparseTag;
    }
    int64_t size = ((int64_t)bi.nFileSizeHigh << 32) | (int64_t)bi.nFileSizeLow;
    DWORD attrs = bi.dwFileAttributes;
    if (GetFileType(h) != FILE_TYPE_DISK) attrs |= FILE_ATTRIBUTE_DEVICE;
    fill_common(out, attrs, tag, size, bi.ftLastWriteTime);
    out[4] = (int64_t)bi.dwVolumeSerialNumber;
    out[5] = ((int64_t)bi.nFileIndexHigh << 32) | (int64_t)bi.nFileIndexLow;
    out[6] = (int64_t)bi.nNumberOfLinks;
    return 1;
}

int32_t pion_fs_std_stat(const char *path, int32_t len, int32_t follow, int64_t *out,
                         char *err_buf, int32_t err_cap) {
    WCHAR *wp = wpath(path, len, err_buf, err_cap);
    if (!wp) return -1;
    DWORD flags = FILE_FLAG_BACKUP_SEMANTICS | (follow ? 0 : FILE_FLAG_OPEN_REPARSE_POINT);
    HANDLE h = CreateFileW(wp, FILE_READ_ATTRIBUTES,
                           FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                           NULL, OPEN_EXISTING, flags, NULL);
    if (h != INVALID_HANDLE_VALUE) {
        DWORD e = 0;
        int ok = fill_from_handle(h, out, &e);
        CloseHandle(h);
        free(wp);
        if (!ok) {
            set_win_err(err_buf, err_cap, "GetFileInformationByHandle failed", e);
            return -1;
        }
        return 0;
    }
    DWORD e = GetLastError();
    if (e != ERROR_SHARING_VIOLATION) {
        set_win_err(err_buf, err_cap, follow ? "stat failed" : "lstat failed", e);
        int32_t below = e == ERROR_PATH_NOT_FOUND ? wpath_not_found_kind(wp) : -1;
        free(wp);
        if (below >= 0) {
            pion_ioerr_tag(err_buf, err_cap, below, (int64_t)e);
            return -1;
        }
        return is_not_found(e) ? 1 : -1;
    }
    /* Only files the OS keeps open exclusively (pagefile.sys) fall back to
     * directory data; it describes the name itself, so a reparse point
     * cannot stand in for its target when following. */
    WIN32_FIND_DATAW fd;
    HANDLE fh = FindFirstFileW(wp, &fd);
    free(wp);
    if (fh == INVALID_HANDLE_VALUE || (follow && (fd.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT))) {
        if (fh != INVALID_HANDLE_VALUE) FindClose(fh);
        set_win_err(err_buf, err_cap, follow ? "stat failed" : "lstat failed", e);
        return -1;
    }
    FindClose(fh);
    int64_t size = ((int64_t)fd.nFileSizeHigh << 32) | (int64_t)fd.nFileSizeLow;
    fill_common(out, fd.dwFileAttributes, follow ? 0 : fd.dwReserved0, size, fd.ftLastWriteTime);
    return 0;
}

int32_t pion_fs_std_fstat(int64_t h, int64_t *out, char *err_buf, int32_t err_cap) {
    if (h < 0) {
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, "metadata: file is closed");
        return -1;
    }
    DWORD e = 0;
    if (!fill_from_handle(to_handle(h), out, &e)) {
        set_win_err(err_buf, err_cap, "GetFileInformationByHandle failed", e);
        return -1;
    }
    return 0;
}

/* ---- deletion through a handle ------------------------------------------ */

/* Marks the open handle for deletion: POSIX semantics (the name goes away at
 * once even if others still hold the file open) ignoring the read-only
 * attribute; on systems without FileDispositionInfoEx the read-only attribute
 * is cleared first and the classic disposition is used. 1 POSIX delete,
 * 2 classic delete, 0 failure (`*err`). */
static int delete_handle(HANDLE h, DWORD *err) {
    FsDispositionInfoEx ex;
    ex.Flags = FS_DISP_DELETE | FS_DISP_POSIX_SEMANTICS | FS_DISP_IGNORE_READONLY;
    if (SetFileInformationByHandle(h, (FILE_INFO_BY_HANDLE_CLASS)FS_FILE_DISPOSITION_INFO_EX_CLASS,
                                   &ex, sizeof ex)) {
        return 1;
    }
    DWORD e = GetLastError();
    if (e == ERROR_DIR_NOT_EMPTY) {
        *err = e;
        return 0;
    }
    FILE_BASIC_INFO bi;
    int cleared = 0;
    if (GetFileInformationByHandleEx(h, FileBasicInfo, &bi, sizeof bi) &&
        (bi.FileAttributes & FILE_ATTRIBUTE_READONLY)) {
        FILE_BASIC_INFO rw = bi;
        rw.FileAttributes &= ~(DWORD)FILE_ATTRIBUTE_READONLY;
        if (rw.FileAttributes == 0) rw.FileAttributes = FILE_ATTRIBUTE_NORMAL;
        cleared = SetFileInformationByHandle(h, FileBasicInfo, &rw, sizeof rw) ? 1 : 0;
    }
    FILE_DISPOSITION_INFO di;
    di.DeleteFile = TRUE;
    if (SetFileInformationByHandle(h, FileDispositionInfo, &di, sizeof di)) return 2;
    *err = GetLastError();
    /* Not deleted: put the read-only attribute back. */
    if (cleared) (void)SetFileInformationByHandle(h, FileBasicInfo, &bi, sizeof bi);
    return 0;
}

/* Opens the entry itself (never its link target) with DELETE access and no
 * FILE_SHARE_DELETE, so nobody can rename or replace it while it is held. */
static HANDLE open_entry(const WCHAR *wp) {
    return CreateFileW(wp, DELETE | FILE_READ_ATTRIBUTES | FILE_WRITE_ATTRIBUTES,
                       FILE_SHARE_READ | FILE_SHARE_WRITE, NULL, OPEN_EXISTING,
                       FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT, NULL);
}

/* 0 plain file / link, 1 real directory (not a reparse point). */
static int handle_is_real_dir(HANDLE h) {
    FILE_ATTRIBUTE_TAG_INFO ti;
    if (!GetFileInformationByHandleEx(h, FileAttributeTagInfo, &ti, sizeof ti)) return 0;
    return (ti.FileAttributes & FILE_ATTRIBUTE_DIRECTORY) &&
           !(ti.FileAttributes & FILE_ATTRIBUTE_REPARSE_POINT);
}

/* want: 0 file only (`remove_file`), 1 empty directory only (`remove_dir`). */
static int32_t delete_path(const char *path, int32_t len, int want, char *err_buf, int32_t err_cap) {
    WCHAR *wp = wpath(path, len, err_buf, err_cap);
    if (!wp) return -1;
    HANDLE h = open_entry(wp);
    if (h == INVALID_HANDLE_VALUE) {
        DWORD e = GetLastError();
        set_win_err(err_buf, err_cap, want ? "remove_dir failed" : "remove_file failed", e);
        fix_below_file(err_buf, err_cap, wp, e);
        free(wp);
        return -1;
    }
    free(wp);
    int is_dir = handle_is_real_dir(h);
    if (want == 0 && is_dir) {
        CloseHandle(h);
        set_err(err_buf, err_cap, PION_IOERR_IS_A_DIRECTORY, "remove_file failed: is a directory");
        return -1;
    }
    if (want == 1 && !is_dir) {
        CloseHandle(h);
        set_err(err_buf, err_cap, PION_IOERR_NOT_A_DIRECTORY, "remove_dir failed: not a directory");
        return -1;
    }
    DWORD e = 0;
    int ok = delete_handle(h, &e);
    CloseHandle(h);
    if (!ok) {
        set_win_err(err_buf, err_cap, want ? "remove_dir failed" : "remove_file failed", e);
        return -1;
    }
    return 0;
}

/* ---- directories ------------------------------------------------------- */

int32_t pion_fs_std_mkdir(const char *path, int32_t len, int32_t mode, char *err_buf, int32_t err_cap) {
    (void)mode;
    WCHAR *wp = wpath(path, len, err_buf, err_cap);
    if (!wp) return -1;
    int32_t rc = 0;
    if (!CreateDirectoryW(wp, NULL)) {
        DWORD e = GetLastError();
        set_win_err(err_buf, err_cap, "CreateDirectoryW failed", e);
        fix_below_file(err_buf, err_cap, wp, e);
        rc = e == ERROR_ALREADY_EXISTS ? 1 : -1;
    }
    free(wp);
    return rc;
}

int32_t pion_fs_std_rmdir(const char *path, int32_t len, char *err_buf, int32_t err_cap) {
    return delete_path(path, len, 1, err_buf, err_cap);
}

int32_t pion_fs_std_unlink(const char *path, int32_t len, char *err_buf, int32_t err_cap) {
    return delete_path(path, len, 0, err_buf, err_cap);
}

typedef struct {
    char *name;
    int kind;
} DirEnt;

static int dirent_cmp(const void *a, const void *b) {
    return strcmp(((const DirEnt *)a)->name, ((const DirEnt *)b)->name);
}

static WCHAR *join_star(const WCHAR *dir) {
    size_t n = wcslen(dir);
    WCHAR *out = (WCHAR *)malloc((n + 3) * sizeof(WCHAR));
    if (!out) return NULL;
    memcpy(out, dir, n * sizeof(WCHAR));
    if (n > 0 && out[n - 1] != L'\\' && out[n - 1] != L'/') out[n++] = L'\\';
    out[n++] = L'*';
    out[n] = L'\0';
    return out;
}

static WCHAR *join_child(const WCHAR *dir, const WCHAR *name) {
    size_t n = wcslen(dir), m = wcslen(name);
    WCHAR *out = (WCHAR *)malloc((n + m + 2) * sizeof(WCHAR));
    if (!out) return NULL;
    memcpy(out, dir, n * sizeof(WCHAR));
    if (n > 0 && out[n - 1] != L'\\' && out[n - 1] != L'/') out[n++] = L'\\';
    memcpy(out + n, name, (m + 1) * sizeof(WCHAR));
    return out;
}

static int is_dot(const WCHAR *n) {
    return n[0] == L'.' && (n[1] == L'\0' || (n[1] == L'.' && n[2] == L'\0'));
}

char *pion_fs_std_read_dir(const char *path, int32_t len, int64_t *len_out,
                           char *err_buf, int32_t err_cap) {
    WCHAR *wp = wpath(path, len, err_buf, err_cap);
    if (!wp) return NULL;
    WCHAR *pat = join_star(wp);
    if (!pat) {
        free(wp);
        set_err(err_buf, err_cap, PION_IOERR_OUT_OF_MEMORY, "read_dir: out of memory");
        return NULL;
    }
    WIN32_FIND_DATAW fd;
    HANDLE fh = FindFirstFileExW(pat, FindExInfoBasic, &fd, FindExSearchNameMatch, NULL, 0);
    free(pat);
    if (fh == INVALID_HANDLE_VALUE) {
        DWORD e = GetLastError();
        set_win_err(err_buf, err_cap, "FindFirstFileExW failed", e);
        /* Say why, as POSIX `opendir` would: open the path itself (following
         * links), so a link loop is ERROR_CANT_RESOLVE_FILENAME and a file is
         * ENOTDIR, whatever FindFirstFileExW reported. */
        HANDLE dh = CreateFileW(wp, FILE_READ_ATTRIBUTES, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                                NULL, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, NULL);
        if (dh == INVALID_HANDLE_VALUE) {
            DWORD oe = GetLastError();
            if (oe != ERROR_SHARING_VIOLATION && oe != e) set_win_err(err_buf, err_cap, "read_dir: open failed", oe);
            fix_below_file(err_buf, err_cap, wp, oe);
        } else {
            FILE_ATTRIBUTE_TAG_INFO ti;
            if (GetFileInformationByHandleEx(dh, FileAttributeTagInfo, &ti, sizeof ti) &&
                !(ti.FileAttributes & FILE_ATTRIBUTE_DIRECTORY)) {
                pion_ioerr_tag(err_buf, err_cap, PION_IOERR_NOT_A_DIRECTORY, (int64_t)e);
            }
            CloseHandle(dh);
        }
        free(wp);
        return NULL;
    }
    free(wp);
    size_t cap = 32, n = 0, bytes = 1;
    DirEnt *ents = (DirEnt *)malloc(cap * sizeof(DirEnt));
    int fail = ents ? 0 : 1;
    DWORD ferr = 0;
    do {
        if (fail) break;
        if (is_dot(fd.cFileName)) continue;
        if (n == cap) {
            DirEnt *ne = (DirEnt *)realloc(ents, cap * 2 * sizeof(DirEnt));
            if (!ne) {
                fail = 1;
                break;
            }
            ents = ne;
            cap *= 2;
        }
        char *nm = wide_to_utf8(fd.cFileName);
        if (!nm) {
            fail = 1;
            break;
        }
        int k;
        if (is_link_tag(fd.dwFileAttributes, fd.dwReserved0)) k = FS_K_LINK;
        else if (fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) k = FS_K_DIR;
        else k = FS_K_FILE;
        ents[n].name = nm;
        ents[n].kind = k;
        bytes += strlen(nm) + 2;
        n++;
    } while (FindNextFileW(fh, &fd));
    if (!fail) {
        ferr = GetLastError();
        if (ferr != ERROR_NO_MORE_FILES) fail = 2;
    }
    FindClose(fh);
    char *out = NULL;
    if (!fail) {
        qsort(ents, n, sizeof(DirEnt), dirent_cmp);
        out = (char *)malloc(bytes);
        if (!out) fail = 1;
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
        if (fail == 2) set_win_err(err_buf, err_cap, "FindNextFileW failed", ferr);
        else set_err(err_buf, err_cap, PION_IOERR_OUT_OF_MEMORY, "read_dir: out of memory");
        return NULL;
    }
    *len_out = (int64_t)pos;
    return out;
}

/* ---- recursive removal --------------------------------------------------- */

/* Removes the entry at `wp` and, for a real directory, everything below it.
 * The entry is opened itself (`FILE_FLAG_OPEN_REPARSE_POINT`) and held
 * without `FILE_SHARE_DELETE` while its children are removed, so it cannot
 * be renamed or swapped for a symlink / junction meanwhile: links are
 * deleted, never followed. Read-only entries are deleted too. Entries that
 * vanish concurrently count as removed. */
/* Win32 error for `ctx` naming the entry it happened on. */
static void set_win_err_at(char *buf, int32_t cap, const char *ctx, const WCHAR *wp, DWORD err) {
    char *u8 = wide_to_utf8(wp);
    char full[600];
    snprintf(full, sizeof full, "%s: %s", ctx, u8 ? u8 : "?");
    free(u8);
    set_win_err(buf, cap, full, err);
}

/* Removes the entry at `wp` and, for a real directory, everything below it.
 * The entry is opened itself (`FILE_FLAG_OPEN_REPARSE_POINT`) and held
 * without `FILE_SHARE_DELETE` while its children are removed, so it cannot
 * be renamed or swapped for a symlink / junction meanwhile: links are
 * deleted, never followed. Read-only entries are deleted too. Entries that
 * vanish concurrently count as removed. `*classic` is set when an entry had
 * to be deleted without POSIX semantics (its name lingers until closed).
 * A directory is enumerated again after any pass that deleted something
 * with POSIX semantics, until a pass sees no entry, so entries an
 * enumeration may skip while its directory changes are still removed. */
static int rm_tree(const WCHAR *wp, int depth, int *classic, char *err_buf, int32_t err_cap) {
    if (depth > 4096) {
        set_win_err_at(err_buf, err_cap, "remove_all: directory tree deeper than 4096 levels", wp, ERROR_CANT_RESOLVE_FILENAME);
        return -1;
    }
    HANDLE h = open_entry(wp);
    if (h == INVALID_HANDLE_VALUE) {
        DWORD e = GetLastError();
        /* A missing path is done, but `f\x` below a file is not missing
         * (POSIX `lstat` says ENOTDIR). */
        int32_t below = depth == 0 && e == ERROR_PATH_NOT_FOUND ? wpath_not_found_kind(wp) : -1;
        if (is_not_found(e) && below < 0) return 0;
        set_win_err_at(err_buf, err_cap, "remove_all: open failed", wp, e);
        if (below >= 0) pion_ioerr_tag(err_buf, err_cap, below, (int64_t)e);
        return -1;
    }
    if (handle_is_real_dir(h)) {
        WCHAR *pat = join_star(wp);
        if (!pat) {
            CloseHandle(h);
            set_err(err_buf, err_cap, PION_IOERR_OUT_OF_MEMORY, "remove_all: out of memory");
            return -1;
        }
        int rc = 0;
        for (;;) {
            int seen = 0, pass_classic = 0;
            WIN32_FIND_DATAW fd;
            HANDLE fh = FindFirstFileExW(pat, FindExInfoBasic, &fd, FindExSearchNameMatch, NULL, 0);
            if (fh == INVALID_HANDLE_VALUE) {
                DWORD e = GetLastError();
                if (e != ERROR_FILE_NOT_FOUND) {
                    set_win_err_at(err_buf, err_cap, "remove_all: FindFirstFileExW failed", wp, e);
                    rc = -1;
                }
                break;
            }
            do {
                if (is_dot(fd.cFileName)) continue;
                seen++;
                WCHAR *child = join_child(wp, fd.cFileName);
                if (!child) {
                    set_err(err_buf, err_cap, PION_IOERR_OUT_OF_MEMORY, "remove_all: out of memory");
                    rc = -1;
                    break;
                }
                rc = rm_tree(child, depth + 1, &pass_classic, err_buf, err_cap);
                free(child);
                if (rc != 0) break;
            } while (FindNextFileW(fh, &fd));
            if (rc == 0) {
                DWORD e = GetLastError();
                if (e != ERROR_NO_MORE_FILES) {
                    set_win_err_at(err_buf, err_cap, "remove_all: FindNextFileW failed", wp, e);
                    rc = -1;
                }
            }
            FindClose(fh);
            if (pass_classic) *classic = 1;
            /* Classic deletes leave their names listed until the last
             * handle closes: another pass would only find those again. */
            if (rc != 0 || seen == 0 || pass_classic) break;
        }
        free(pat);
        if (rc != 0) {
            CloseHandle(h);
            return -1;
        }
    }
    DWORD e = 0;
    int ok = delete_handle(h, &e);
    CloseHandle(h);
    if (ok == 2) *classic = 1;
    if (!ok && !is_not_found(e)) {
        set_win_err_at(err_buf, err_cap, "remove_all: delete failed", wp, e);
        return -1;
    }
    return 0;
}

int32_t pion_fs_std_remove_all(const char *path, int32_t len, char *err_buf, int32_t err_cap) {
    WCHAR *wp = wpath(path, len, err_buf, err_cap);
    if (!wp) return -1;
    /* Children are joined onto the root: start from the `\\?\` form so a
     * deep tree does not run past MAX_PATH. */
    wp = long_path_ex(wp, 1);
    int classic = 0;
    int32_t rc = rm_tree(wp, 0, &classic, err_buf, err_cap);
    free(wp);
    return rc;
}

/* ---- copy ------------------------------------------------------------- */

static int same_file(const WCHAR *a, const WCHAR *b) {
    HANDLE ha = CreateFileW(a, FILE_READ_ATTRIBUTES, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                            NULL, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, NULL);
    if (ha == INVALID_HANDLE_VALUE) return 0;
    HANDLE hb = CreateFileW(b, FILE_READ_ATTRIBUTES, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                            NULL, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, NULL);
    if (hb == INVALID_HANDLE_VALUE) {
        CloseHandle(ha);
        return 0;
    }
    BY_HANDLE_FILE_INFORMATION ia, ib;
    int same = GetFileInformationByHandle(ha, &ia) && GetFileInformationByHandle(hb, &ib) &&
               ia.dwVolumeSerialNumber == ib.dwVolumeSerialNumber &&
               ia.nFileIndexHigh == ib.nFileIndexHigh && ia.nFileIndexLow == ib.nFileIndexLow;
    CloseHandle(ha);
    CloseHandle(hb);
    return same;
}

/* `CopyFileW` (contents, attributes incl. read-only, timestamps). */
int64_t pion_fs_std_copy_file(const char *src, int32_t slen, const char *dst, int32_t dlen,
                              char *err_buf, int32_t err_cap) {
    WCHAR *ws = wpath(src, slen, err_buf, err_cap);
    if (!ws) return -1;
    WCHAR *wd = wpath(dst, dlen, err_buf, err_cap);
    if (!wd) {
        free(ws);
        return -1;
    }
    WIN32_FILE_ATTRIBUTE_DATA ad;
    int64_t rc = -1;
    if (!GetFileAttributesExW(ws, GetFileExInfoStandard, &ad)) {
        DWORD e = GetLastError();
        set_win_err(err_buf, err_cap, "copy: source failed", e);
        fix_below_file(err_buf, err_cap, ws, e);
    } else if (ad.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) {
        set_err(err_buf, err_cap, PION_IOERR_IS_A_DIRECTORY, "copy: source is not a regular file");
    } else if (same_file(ws, wd)) {
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, "copy: source and destination are the same file");
    } else if (!CopyFileW(ws, wd, FALSE)) {
        DWORD e = GetLastError();
        set_win_err(err_buf, err_cap, "CopyFileW failed", e);
        /* Copying onto a directory: POSIX `open(dst, O_WRONLY)` says EISDIR. */
        if ((e == ERROR_ACCESS_DENIED || e == ERROR_FILE_EXISTS || e == ERROR_ALREADY_EXISTS) && wpath_is_dir(wd)) {
            pion_ioerr_tag(err_buf, err_cap, PION_IOERR_IS_A_DIRECTORY, (int64_t)e);
        }
        fix_below_file(err_buf, err_cap, wd, e);
    } else if (!GetFileAttributesExW(wd, GetFileExInfoStandard, &ad)) {
        set_win_err(err_buf, err_cap, "copy: destination stat failed", GetLastError());
    } else {
        rc = ((int64_t)ad.nFileSizeHigh << 32) | (int64_t)ad.nFileSizeLow;
    }
    free(ws);
    free(wd);
    return rc;
}

/* ---- temp / random / canonical path ------------------------------------ */

typedef DWORD(WINAPI *GetTempPath2WFn)(DWORD, LPWSTR);

/* malloc'd temporary directory: `GetTempPath2W` (Windows 11 / Server 2022+,
 * looked up at run time) else `GetTempPathW`, trailing `\` removed. */
char *pion_fs_std_temp_dir(void) {
    WCHAR buf[MAX_PATH + 2];
    DWORD n = 0;
    HMODULE k32 = GetModuleHandleW(L"kernel32.dll");
    GetTempPath2WFn f2 = k32 ? (GetTempPath2WFn)(void (*)(void))GetProcAddress(k32, "GetTempPath2W") : NULL;
    if (f2) n = f2(MAX_PATH + 1, buf);
    if (n == 0 || n > MAX_PATH + 1) n = GetTempPathW(MAX_PATH + 1, buf);
    if (n == 0 || n > MAX_PATH + 1) return NULL;
    while (n > 3 && buf[n - 1] == L'\\') n--;
    buf[n] = L'\0';
    return wide_to_utf8(buf);
}

/* 64 bits from the CRT CSPRNG (`rand_s`, RtlGenRandom). */
int64_t pion_fs_std_random(void) {
    unsigned int a = 0, b = 0;
    if (rand_s(&a) != 0 || rand_s(&b) != 0) {
        LARGE_INTEGER t;
        QueryPerformanceCounter(&t);
        return (int64_t)((uint64_t)t.QuadPart * 0x9E3779B97F4A7C15ull ^ (uint64_t)GetCurrentProcessId());
    }
    return (int64_t)(((uint64_t)a << 32) | (uint64_t)b);
}

/* The canonicalization below is `pion_fs_canon_path` (runtime/pion_cli.c)
 * verbatim: `GetFinalPathNameByHandleW` on the longest existing prefix with
 * the missing tail appended, `\\?\` / `\\?\UNC\` stripped, dangling reparse
 * points refused. */
static wchar_t *canon_utf8_to_wide(const char *data, size_t len) {
    if (!data || len == 0 || len > (size_t)INT_MAX || memchr(data, '\0', len) != NULL) {
        return NULL;
    }
    int wlen = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, data, (int)len, NULL, 0);
    if (wlen <= 0) return NULL;
    wchar_t *wp = (wchar_t *)malloc(((size_t)wlen + 1) * sizeof(wchar_t));
    if (!wp) return NULL;
    if (MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, data, (int)len, wp, wlen) != wlen) {
        free(wp);
        return NULL;
    }
    wp[wlen] = L'\0';
    return wp;
}

static wchar_t *canon_final_path(HANDLE h, wchar_t **src_out, DWORD *slen_out) {
    DWORD cap = 260;
    wchar_t *wbuf = NULL;
    DWORD n = 0;
    for (;;) {
        wchar_t *nb = (wchar_t *)realloc(wbuf, (size_t)cap * sizeof(wchar_t));
        if (!nb) {
            free(wbuf);
            return NULL;
        }
        wbuf = nb;
        n = GetFinalPathNameByHandleW(h, wbuf, cap, FILE_NAME_NORMALIZED);
        if (n == 0) {
            free(wbuf);
            return NULL;
        }
        if (n < cap) break;
        if (n > (1u << 20)) {
            free(wbuf);
            return NULL;
        }
        cap = n + 1;
    }
    wchar_t *src = wbuf;
    DWORD slen = n;
    if (slen >= 8 && memcmp(src, L"\\\\?\\UNC\\", 8 * sizeof(wchar_t)) == 0) {
        src += 6;
        slen -= 6;
        src[0] = L'\\';
    } else if (slen >= 4 && memcmp(src, L"\\\\?\\", 4 * sizeof(wchar_t)) == 0) {
        src += 4;
        slen -= 4;
    }
    if (slen == 0 || slen > (DWORD)INT_MAX) {
        free(wbuf);
        return NULL;
    }
    *src_out = src;
    *slen_out = slen;
    return wbuf;
}

static char *canon_wide_to_cstr(const wchar_t *src, DWORD slen) {
    if (slen == 0 || slen > (DWORD)INT_MAX) return NULL;
    int u8len = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, src, (int)slen, NULL, 0, NULL, NULL);
    if (u8len <= 0) return NULL;
    char *u8buf = (char *)malloc((size_t)u8len + 1);
    if (!u8buf) return NULL;
    if (WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, src, (int)slen, u8buf, u8len, NULL, NULL) != u8len) {
        free(u8buf);
        return NULL;
    }
    u8buf[u8len] = '\0';
    return u8buf;
}

static char *canon_path(const char *path) {
    if (!path || path[0] == '\0') return NULL;
    wchar_t *wp = canon_utf8_to_wide(path, strlen(path));
    if (!wp) return NULL;
    DWORD fcap = GetFullPathNameW(wp, 0, NULL, NULL);
    if (fcap == 0 || fcap > (1u << 20)) {
        free(wp);
        return NULL;
    }
    wchar_t *full = (wchar_t *)malloc(((size_t)fcap + 1) * sizeof(wchar_t));
    if (!full) {
        free(wp);
        return NULL;
    }
    DWORD flen = GetFullPathNameW(wp, fcap, full, NULL);
    free(wp);
    if (flen == 0 || flen >= fcap) {
        free(full);
        return NULL;
    }
    full[flen] = L'\0';
    DWORD cut = flen;
    char *out = NULL;
    for (;;) {
        wchar_t saved = full[cut];
        full[cut] = L'\0';
        HANDLE h = CreateFileW(full, 0, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                               NULL, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, NULL);
        if (h != INVALID_HANDLE_VALUE) {
            full[cut] = saved;
            wchar_t *src = NULL;
            DWORD slen = 0;
            wchar_t *wbuf = canon_final_path(h, &src, &slen);
            CloseHandle(h);
            if (!wbuf) {
                free(full);
                return NULL;
            }
            DWORD tail_off = cut;
            while (tail_off < flen && full[tail_off] == L'\\') tail_off++;
            DWORD tail_len = flen - tail_off;
            if (tail_len == 0) {
                out = canon_wide_to_cstr(src, slen);
            } else {
                int need_sep = (slen > 0 && src[slen - 1] != L'\\') ? 1 : 0;
                DWORD total = slen + (DWORD)need_sep + tail_len;
                wchar_t *comb = (wchar_t *)malloc((size_t)total * sizeof(wchar_t));
                if (comb) {
                    memcpy(comb, src, (size_t)slen * sizeof(wchar_t));
                    if (need_sep) comb[slen] = L'\\';
                    memcpy(comb + slen + need_sep, full + tail_off, (size_t)tail_len * sizeof(wchar_t));
                    out = canon_wide_to_cstr(comb, total);
                    free(comb);
                }
            }
            free(wbuf);
            free(full);
            return out;
        }
        DWORD gle = GetLastError();
        DWORD attr = GetFileAttributesW(full);
        full[cut] = saved;
        if (gle == ERROR_CANT_RESOLVE_FILENAME) {
            free(full);
            SetLastError(gle);
            return NULL;
        }
        if (attr != INVALID_FILE_ATTRIBUTES && (attr & FILE_ATTRIBUTE_REPARSE_POINT)) {
            /* A dangling link or junction: report why its target failed. */
            free(full);
            SetLastError(gle);
            return NULL;
        }
        if (cut == 0 || (cut == 3 && full[1] == L':' && full[2] == L'\\')) break;
        DWORD prev = cut;
        while (prev > 0 && full[prev - 1] == L'\\') prev--;
        while (prev > 0 && full[prev - 1] != L'\\') prev--;
        if (prev == 0) break;
        if (prev == 3 && full[1] == L':' && full[2] == L'\\') {
            cut = 3;
        } else {
            cut = prev - 1;
            if (cut == 2 && full[1] == L':') cut = 3;
            else if (cut == 0) break;
        }
    }
    out = canon_wide_to_cstr(full, flen);
    free(full);
    return out;
}

char *pion_fs_std_canonicalize(const char *path, int32_t len, char *err_buf, int32_t err_cap) {
    if (!path || len <= 0 || strlen(path) != (size_t)len) {
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, "path must be non-empty and NUL-free");
        return NULL;
    }
    /* Invalid UTF-8 is InvalidInput here as in every other entry (`wpath`). */
    WCHAR *chk = utf8_to_wide(path);
    if (!chk) {
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, "path is not valid UTF-8");
        return NULL;
    }
    free(chk);
    SetLastError(0);
    char *out = canon_path(path);
    if (!out) {
        DWORD e = GetLastError();
        if (e != 0) set_win_err(err_buf, err_cap, "canonicalize failed", e);
        else set_err(err_buf, err_cap, PION_IOERR_OTHER, "canonicalize failed (invalid UTF-8, symlink loop or dangling link)");
    }
    return out;
}

/* ---- advisory locks ---------------------------------------------------- */

/* `LockFileEx` on byte 0 (the `pion_fs_trylock` range); the kernel releases
 * it when the handle closes or the holder dies. 0 acquired, 1 held by
 * someone else (non-blocking only), -1 error. */
int32_t pion_fs_std_lock(int64_t h, int32_t shared, int32_t nonblock, char *err_buf, int32_t err_cap) {
    if (h < 0) {
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, "lock: file is closed");
        return -1;
    }
    OVERLAPPED ov;
    memset(&ov, 0, sizeof ov);
    DWORD fl = (shared ? 0 : LOCKFILE_EXCLUSIVE_LOCK) | (nonblock ? LOCKFILE_FAIL_IMMEDIATELY : 0);
    if (LockFileEx(to_handle(h), fl, 0, 1, 0, &ov)) return 0;
    DWORD e = GetLastError();
    if (nonblock && (e == ERROR_LOCK_VIOLATION || e == ERROR_IO_PENDING)) return 1;
    set_win_err(err_buf, err_cap, "LockFileEx failed", e);
    return -1;
}

int32_t pion_fs_std_unlock(int64_t h, char *err_buf, int32_t err_cap) {
    if (h < 0) {
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, "unlock: file is closed");
        return -1;
    }
    OVERLAPPED ov;
    memset(&ov, 0, sizeof ov);
    if (!UnlockFileEx(to_handle(h), 0, 1, 0, &ov)) {
        DWORD e = GetLastError();
        if (e == ERROR_NOT_LOCKED) return 0;
        set_win_err(err_buf, err_cap, "UnlockFileEx failed", e);
        return -1;
    }
    return 0;
}

/* ---- atomic exchange, symlinks ------------------------------------------ */

/* Whether directory `wp` has no entries besides `.` / `..`. */
static int wdir_is_empty(const WCHAR *wp) {
    WCHAR *pat = join_star((WCHAR *)wp);
    if (!pat) return 0;
    WIN32_FIND_DATAW fd;
    HANDLE fh = FindFirstFileExW(pat, FindExInfoBasic, &fd, FindExSearchNameMatch, NULL, 0);
    free(pat);
    if (fh == INVALID_HANDLE_VALUE) return 0;
    int empty = 1;
    do {
        if (!is_dot(fd.cFileName)) {
            empty = 0;
            break;
        }
    } while (FindNextFileW(fh, &fd));
    FindClose(fh);
    return empty;
}

/* A real directory (not a link to one), or -1 when `wp` does not exist. */
static int wpath_real_dir(const WCHAR *wp) {
    DWORD a = GetFileAttributesW(wp);
    if (a == INVALID_FILE_ATTRIBUTES) return -1;
    return (a & FILE_ATTRIBUTE_DIRECTORY) && !(a & FILE_ATTRIBUTE_REPARSE_POINT);
}

/* `MoveFileExW(MOVEFILE_REPLACE_EXISTING)` without `MOVEFILE_COPY_ALLOWED`:
 * an existing file `to` is replaced atomically, another volume is
 * ERROR_NOT_SAME_DEVICE (CrossesDevices), never a silent copy. Windows never
 * replaces an existing directory; failures are reported as POSIX `rename`
 * would: a file onto a directory IsADirectory, a directory onto a file
 * NotADirectory, onto a non-empty directory DirectoryNotEmpty, onto an empty
 * one AlreadyExists (POSIX would replace it), into its own subtree
 * InvalidInput. */
int32_t pion_fs_std_rename(const char *from, int32_t flen, const char *to, int32_t tlen,
                           char *err_buf, int32_t err_cap) {
    WCHAR *wf = wpath(from, flen, err_buf, err_cap);
    if (!wf) return -1;
    WCHAR *wt = wpath(to, tlen, err_buf, err_cap);
    if (!wt) {
        free(wf);
        return -1;
    }
    int32_t rc = 0;
    if (!MoveFileExW(wf, wt, MOVEFILE_REPLACE_EXISTING)) {
        DWORD e = GetLastError();
        set_win_err(err_buf, err_cap, "MoveFileExW failed", e);
        int fdir = wpath_real_dir(wf);
        int tdir = wpath_real_dir(wt);
        size_t fl = wcslen(wf);
        if (fdir == 1 && wcsncmp(wt, wf, fl) == 0 && (wt[fl] == L'\\' || wt[fl] == L'/')) {
            pion_ioerr_tag(err_buf, err_cap, PION_IOERR_INVALID_INPUT, (int64_t)e);
        } else if (fdir >= 0 && tdir >= 0 && e != ERROR_NOT_SAME_DEVICE) {
            int32_t k = -1;
            if (!fdir && tdir) k = PION_IOERR_IS_A_DIRECTORY;
            else if (fdir && !tdir) k = PION_IOERR_NOT_A_DIRECTORY;
            else if (fdir && tdir) k = wdir_is_empty(wt) ? PION_IOERR_ALREADY_EXISTS : PION_IOERR_DIRECTORY_NOT_EMPTY;
            if (k >= 0) pion_ioerr_tag(err_buf, err_cap, k, (int64_t)e);
        } else if (e == ERROR_PATH_NOT_FOUND || e == ERROR_FILE_NOT_FOUND) {
            /* Which side is missing, as POSIX would say it (ENOTDIR / ELOOP). */
            if (fdir < 0) fix_below_file(err_buf, err_cap, wf, ERROR_PATH_NOT_FOUND);
            else fix_below_file(err_buf, err_cap, wt, ERROR_PATH_NOT_FOUND);
        }
        rc = -1;
    }
    free(wf);
    free(wt);
    return rc;
}

/* Windows has no atomic exchange of two names: always -2 (unsupported). */
int32_t pion_fs_std_rename_exchange(const char *a, int32_t alen, const char *b, int32_t blen,
                                    char *err_buf, int32_t err_cap) {
    WCHAR *wa = wpath(a, alen, err_buf, err_cap);
    if (!wa) return -1;
    WCHAR *wb = wpath(b, blen, err_buf, err_cap);
    free(wa);
    if (!wb) return -1;
    free(wb);
    set_err(err_buf, err_cap, PION_IOERR_UNSUPPORTED,
            "unsupported: rename_exchange: Windows has no atomic exchange of two paths");
    return -2;
}

#ifndef SYMBOLIC_LINK_FLAG_DIRECTORY
#define SYMBOLIC_LINK_FLAG_DIRECTORY 0x1
#endif
#ifndef SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE
#define SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE 0x2
#endif

static int is_abs_wide(const WCHAR *p) {
    return p[0] == L'\\' || p[0] == L'/' ||
           (((p[0] >= L'A' && p[0] <= L'Z') || (p[0] >= L'a' && p[0] <= L'z')) && p[1] == L':');
}

/* `CreateSymbolicLinkW(link, target)` (Go `os.Symlink`): `/` in the target
 * becomes `\`; a directory link when the target — resolved against the
 * link's directory if relative — is an existing directory, else a file link;
 * unprivileged creation (Developer Mode) is requested and retried without
 * the flag on systems that reject it. */
int32_t pion_fs_std_symlink(const char *target, int32_t tlen, const char *link, int32_t llen,
                            char *err_buf, int32_t err_cap) {
    if (!target || tlen <= 0 || strlen(target) != (size_t)tlen) {
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, "symlink target must be non-empty and NUL-free");
        return -1;
    }
    WCHAR *wt = utf8_to_wide(target);
    if (!wt) {
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, "symlink target is not valid UTF-8");
        return -1;
    }
    for (WCHAR *q = wt; *q; q++) {
        if (*q == L'/') *q = L'\\';
    }
    WCHAR *wl = wpath(link, llen, err_buf, err_cap);
    if (!wl) {
        free(wt);
        return -1;
    }
    WCHAR *probe = NULL;
    if (is_abs_wide(wt)) {
        probe = _wcsdup(wt);
    } else {
        WCHAR *ld = utf8_to_wide(link);
        if (ld) {
            for (WCHAR *q = ld; *q; q++) {
                if (*q == L'/') *q = L'\\';
            }
            WCHAR *slash = wcsrchr(ld, L'\\');
            if (slash) {
                slash[1] = L'\0';
                probe = join_child(ld, wt);
            } else {
                probe = _wcsdup(wt);
            }
            free(ld);
        }
    }
    DWORD flags = 0;
    if (probe) {
        probe = long_path(probe);
        DWORD a = GetFileAttributesW(probe);
        if (a != INVALID_FILE_ATTRIBUTES && (a & FILE_ATTRIBUTE_DIRECTORY)) flags |= SYMBOLIC_LINK_FLAG_DIRECTORY;
        free(probe);
    }
    BOOLEAN ok = CreateSymbolicLinkW(wl, wt, flags | SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE);
    DWORD e = ok ? 0 : GetLastError();
    if (!ok && e == ERROR_INVALID_PARAMETER) {
        ok = CreateSymbolicLinkW(wl, wt, flags);
        e = ok ? 0 : GetLastError();
    }
    free(wt);
    if (!ok) {
        set_win_err(err_buf, err_cap, "CreateSymbolicLinkW failed", e);
        /* Onto an existing directory Windows says ERROR_ACCESS_DENIED; POSIX
         * `symlink` says EEXIST for anything already at the name. */
        if (e == ERROR_ACCESS_DENIED && GetFileAttributesW(wl) != INVALID_FILE_ATTRIBUTES) {
            pion_ioerr_tag(err_buf, err_cap, PION_IOERR_ALREADY_EXISTS, (int64_t)e);
        }
        fix_below_file(err_buf, err_cap, wl, e);
        free(wl);
        return -1;
    }
    free(wl);
    return 0;
}

#endif /* _WIN32 */
