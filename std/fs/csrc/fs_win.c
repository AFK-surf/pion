/* std/fs Windows glue (MSVC, MinGW-w64 and arm64 Windows; kernel32 + CRT
 * only): streaming file handles, structured metadata, directories,
 * handle-held recursive removal, file copy, temporary names, path
 * canonicalization and advisory file locks. Linked only into programs that
 * import `fs` (`[link.windows] c_sources`).
 *
 * Paths are strict UTF-8 converted to UTF-16 (the std/os rules: empty paths,
 * embedded NUL and invalid UTF-8 are refused); paths of 248+ UTF-16 units are
 * made absolute and given the `\\?\` (`\\?\UNC\`) prefix so they work past
 * `MAX_PATH` without a long-path manifest, except device (`\\.\`) and
 * verbatim (`\\?\`) paths, which pass as given (`fs_path_ns.h`). A named
 * pipe (`\\.\pipe\<name>`, `\\?\pipe\<name>`, `\\<server>\pipe\<name>`,
 * `\\?\UNC\<server>\pipe\<name>`, `\\.\UNC\<server>\pipe\<name>`) is opened with identification-only
 * security quality of service. Handles are never inheritable.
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
#include "pion_win_sddl.h"
#include "fs_scratch.h"
#include "fs_list.h"
#include "fs_path_ns.h"
#include "fs_lock_range.h"
#include "fs_shared_map.h"

#define FS_O_READ 1
#define FS_O_WRITE 2
#define FS_O_APPEND 4
#define FS_O_TRUNC 8
#define FS_O_CREATE 16
#define FS_O_CREATE_NEW 32
#define FS_O_NOFOLLOW 64
#define FS_O_REJECT_ALL_REPARSE 256

#define FS_K_FILE 0
#define FS_K_DIR 1
#define FS_K_LINK 2
#define FS_K_OTHER 3

/* See fs_posix.c. */
#define FS_STAT_FOLLOW 1
#define FS_STAT_TRY 2
#define FS_STAT_MISSING 2
#define FS_DIR_STAT_TRY 4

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

/* NTFS POSIX-semantics rename replacing a target briefly exposes
 * STATUS_DELETE_PENDING (0xC0000056) or STATUS_FILE_DELETED (0xC0000123)
 * while the old FCB is being torn down; Win32 maps both to ERROR_ACCESS_DENIED
 * (5). Query ntdll!RtlGetLastNtStatus (reads TEB->LastStatusValue, no syscall)
 * so transient delete/replace-window opens/renames retry with bounded backoff
 * (12 retries, requested Sleep backoff totaling 352 ms) while genuine
 * STATUS_ACCESS_DENIED (0xC0000022) fails immediately with 0 delay. */
#define FS_STATUS_DELETE_PENDING 0xC0000056u
#define FS_STATUS_FILE_DELETED 0xC0000123u
#define FS_DELETE_PENDING_RETRIES 12
static const DWORD k_delete_pending_delays_ms[FS_DELETE_PENDING_RETRIES] = { 0, 1, 1, 2, 4, 8, 16, 32, 32, 64, 64, 128 };

typedef LONG (WINAPI *FsRtlGetLastNtStatusFn)(void);
static void *volatile g_rtl_last_ntstatus = NULL;

/* Callers must resolve BEFORE the Win32 call whose NTSTATUS they intend to
 * inspect, because GetModuleHandleW/GetProcAddress may overwrite
 * TEB->LastStatusValue on the first lookup. Sentinel `(void *)(uintptr_t)1`
 * caches absence so the lookup never repeats. */
static FsRtlGetLastNtStatusFn resolve_rtl_last_ntstatus(void) {
    void *p = InterlockedCompareExchangePointer(&g_rtl_last_ntstatus, NULL, NULL);
    if (p == NULL) {
        HMODULE ntdll = GetModuleHandleW(L"ntdll.dll");
        FARPROC fp = ntdll ? GetProcAddress(ntdll, "RtlGetLastNtStatus") : NULL;
        void *val = fp ? (void *)(uintptr_t)fp : (void *)(uintptr_t)1;
        InterlockedCompareExchangePointer(&g_rtl_last_ntstatus, val, NULL);
        p = val;
    }
    if (p == (void *)(uintptr_t)1) return NULL;
    return (FsRtlGetLastNtStatusFn)(uintptr_t)p;
}

/* Test seams: `pionc test std/fs` (csrc/fs_test_win.c) installs callbacks
 * invoked on each transient retry before Sleep and to inject NTSTATUS values
 * (such as STATUS_FILE_DELETED). Always NULL in normal programs. */
void (*pion_fs_std_delete_pending_hook)(int attempt) = NULL;
uint32_t (*pion_fs_std_ntstatus_hook)(void) = NULL;

#define FS_DENIED_CTX_CAP 128

/* Called immediately after GetLastError() == ERROR_ACCESS_DENIED. Use one
 * sample for both the retry decision and the final diagnostic. Only write
 * the caller's context on terminal failure. */
static int retry_denied(FsRtlGetLastNtStatusFn get_ntstatus, int allow_retry, int retries,
                        const char *prefix, char ctx[FS_DENIED_CTX_CAP]) {
    uint32_t (*nts_hook)(void) = pion_fs_std_ntstatus_hook;
    int has_ntstatus = (nts_hook != NULL || get_ntstatus != NULL);
    uint32_t status = nts_hook ? nts_hook() : (get_ntstatus ? (uint32_t)get_ntstatus() : 0);
    int is_dp = (status == FS_STATUS_DELETE_PENDING);
    int is_fd = (status == FS_STATUS_FILE_DELETED);
    int transient = allow_retry && (is_dp || is_fd);
    if (transient && retries < FS_DELETE_PENDING_RETRIES) {
        if (pion_fs_std_delete_pending_hook) pion_fs_std_delete_pending_hook(retries);
        Sleep(k_delete_pending_delays_ms[retries]);
        return 1;
    }
    if (has_ntstatus) {
        const char *tag = is_dp ? " (STATUS_DELETE_PENDING)"
                        : is_fd ? " (STATUS_FILE_DELETED)"
                        : "";
        snprintf(ctx, FS_DENIED_CTX_CAP, "%s%s (last_ntstatus=0x%08x, retries=%d)",
                 prefix, tag, (unsigned)status, retries);
    } else {
        snprintf(ctx, FS_DENIED_CTX_CAP, "%s (last_ntstatus=unavailable, retries=%d)", prefix, retries);
    }
    return 0;
}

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
 * `force`) or when it is a device (`\\.\`) or verbatim (`\\?\`) path,
 * which the OS takes as is, else the absolute `\\?\C:\...` /
 * `\\?\UNC\...`. */
static WCHAR *long_path_ex(WCHAR *w, int force) {
    if (!w) return NULL; /* a failed allocation passed straight in */
    size_t n = wcslen(w);
    if ((n < 248 && !force) || pion_fs_path_is_device_or_verbatim((const uint16_t *)w)) return w;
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

int32_t pion_fs_std_set_len(int64_t h, int64_t size, char *err_buf, int32_t err_cap);

static int handle_id(HANDLE h, DWORD *vol, DWORD *hi, DWORD *lo);

static int reject_reparse(int32_t flags, const FILE_ATTRIBUTE_TAG_INFO *ti) {
    return (ti->FileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) &&
           ((flags & FS_O_REJECT_ALL_REPARSE) || (ti->ReparseTag & 0x20000000u));
}

/* A directory link can deny write access before we can inspect its tag.
 * This lookup only refines the error, never authorizes an open. */
static int denied_reparse(const WCHAR *wp, int32_t flags) {
    HANDLE h = CreateFileW(wp, FILE_READ_ATTRIBUTES, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                           NULL, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT, NULL);
    if (h == INVALID_HANDLE_VALUE) return 0;
    FILE_ATTRIBUTE_TAG_INFO ti;
    int refused = GetFileInformationByHandleEx(h, FileAttributeTagInfo, &ti, sizeof ti) && reject_reparse(flags, &ti);
    CloseHandle(h);
    return refused;
}

/* Non-surrogate entries need the filesystem filter for normal data I/O.
 * Keep the first handle alive until both identities have been compared.
 * The caller owns *h on both success and failure. */
static int check_nofollow(HANDLE *h, const WCHAR *wp, int32_t flags, DWORD access, DWORD disp, DWORD attrs, DWORD share,
                          char *err_buf, int32_t err_cap) {
    FILE_ATTRIBUTE_TAG_INFO ti;
    if (!GetFileInformationByHandleEx(*h, FileAttributeTagInfo, &ti, sizeof ti)) {
        set_win_err(err_buf, err_cap, "open: FileAttributeTagInfo failed", GetLastError());
        return 0;
    }
    if (!(ti.FileAttributes & FILE_ATTRIBUTE_REPARSE_POINT)) return 1;
    if (reject_reparse(flags, &ti)) {
        set_err(err_buf, err_cap, PION_IOERR_FILESYSTEM_LOOP, "open refused a reparse point");
        return 0;
    }
    DWORD vol, hi, lo, vol2, hi2, lo2;
    if (!handle_id(*h, &vol, &hi, &lo)) {
        set_win_err(err_buf, err_cap, "open: file identity failed", GetLastError());
        return 0;
    }
    HANDLE h2 = CreateFileW(wp, access, share,
                            NULL, disp, attrs & ~FILE_FLAG_OPEN_REPARSE_POINT, NULL);
    if (h2 == INVALID_HANDLE_VALUE) {
        set_win_err(err_buf, err_cap, "open: reparse reopen failed", GetLastError());
        return 0;
    }
    if (!handle_id(h2, &vol2, &hi2, &lo2)) {
        set_win_err(err_buf, err_cap, "open: reopened file identity failed", GetLastError());
        CloseHandle(h2);
        return 0;
    }
    if (vol != vol2 || hi != hi2 || lo != lo2) {
        CloseHandle(h2);
        set_err(err_buf, err_cap, PION_IOERR_FILESYSTEM_LOOP, "open: reparse entry changed");
        return 0;
    }
    CloseHandle(*h);
    *h = h2;
    return 1;
}

static int verify_under(HANDLE child, HANDLE parent, char *err, int32_t cap);
static int64_t open_wide(WCHAR *wp, HANDLE parent, int32_t flags, int32_t mode, char *err_buf, int32_t err_cap);

int64_t pion_fs_std_open(const char *path, int32_t len, int32_t flags, int32_t mode,
                         char *err_buf, int32_t err_cap) {
    WCHAR *wp = wpath(path, len, err_buf, err_cap);
    if (!wp) return -1;
    return open_wide(wp, NULL, flags, mode, err_buf, err_cap);
}

/* Takes ownership of wp. */
static int64_t open_wide(WCHAR *wp, HANDLE parent, int32_t flags, int32_t mode, char *err_buf, int32_t err_cap) {
    DWORD access = 0;
    if (flags & FS_O_READ) access |= GENERIC_READ;
    if (flags & FS_O_NOFOLLOW) access |= FILE_READ_ATTRIBUTES;
    if (flags & FS_O_APPEND) access |= FILE_GENERIC_WRITE & ~(DWORD)FILE_WRITE_DATA;
    else if (flags & FS_O_WRITE) access |= GENERIC_WRITE;
    /* Check the opened entry before any truncation, including CREATE_ALWAYS. */
    int defer_trunc = (flags & FS_O_NOFOLLOW) && (flags & FS_O_TRUNC) && !(flags & FS_O_CREATE_NEW);
    DWORD disp;
    if (flags & FS_O_CREATE_NEW) disp = CREATE_NEW;
    else if (defer_trunc) disp = (flags & FS_O_CREATE) ? OPEN_ALWAYS : OPEN_EXISTING;
    else if ((flags & FS_O_CREATE) && (flags & FS_O_TRUNC)) disp = CREATE_ALWAYS;
    else if (flags & FS_O_CREATE) disp = OPEN_ALWAYS;
    else if (flags & FS_O_TRUNC) disp = TRUNCATE_EXISTING;
    else disp = OPEN_EXISTING;
    DWORD attrs = FILE_FLAG_BACKUP_SEMANTICS;
    if (flags & FS_O_NOFOLLOW) attrs |= FILE_FLAG_OPEN_REPARSE_POINT;
    attrs |= (mode & 0200) ? FILE_ATTRIBUTE_NORMAL : FILE_ATTRIBUTE_READONLY;
    /* A named pipe's server may only identify this client, never act as it
     * (without these flags a server that took the pipe name could). Pipes
     * only: SECURITY_SQOS_PRESENT is the same bit as FILE_FLAG_OPEN_NO_RECALL
     * (both 0x100000 in mingw-w64's winbase.h), which on a file asks for its
     * data not to be recalled from remote storage. */
    if (pion_fs_path_is_pipe((const uint16_t *)wp)) attrs |= SECURITY_SQOS_PRESENT | SECURITY_IDENTIFICATION;
    PSECURITY_DESCRIPTOR owner_sd = NULL;
    SECURITY_ATTRIBUTES sa;
    LPSECURITY_ATTRIBUTES lpsa = NULL;
    if ((flags & (FS_O_CREATE | FS_O_CREATE_NEW)) && mode >= 0 && mode <= 07777 && (mode & 077) == 0) {
        DWORD se = 0;
        if (!pion_win_sddl_alloc_sd(0, &owner_sd, &se)) {
            free(wp);
            set_win_err(err_buf, err_cap, "owner-only security descriptor failed", se);
            return -1;
        }
        memset(&sa, 0, sizeof(sa));
        sa.nLength = sizeof(sa);
        sa.lpSecurityDescriptor = owner_sd;
        sa.bInheritHandle = FALSE;
        lpsa = &sa;
    }
    FsRtlGetLastNtStatusFn get_ntstatus = resolve_rtl_last_ntstatus();
    HANDLE h = INVALID_HANDLE_VALUE;
    DWORD e = 0;
    char denied[FS_DENIED_CTX_CAP];
    for (int attempt = 0;; attempt++) {
        h = CreateFileW(wp, access, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                        lpsa, disp, attrs, NULL);
        if (h != INVALID_HANDLE_VALUE) break;
        e = GetLastError();
        if (e != ERROR_ACCESS_DENIED || !retry_denied(get_ntstatus, 1, attempt, "CreateFileW failed", denied)) break;
    }
    if (owner_sd) LocalFree(owner_sd);
    if (h == INVALID_HANDLE_VALUE) {
        if ((flags & FS_O_NOFOLLOW) && !(flags & FS_O_CREATE_NEW) &&
            e == ERROR_ACCESS_DENIED && denied_reparse(wp, flags)) {
            free(wp);
            set_err(err_buf, err_cap, PION_IOERR_FILESYSTEM_LOOP, "open refused a reparse point");
            return -1;
        }
        set_win_err(err_buf, err_cap, e == ERROR_ACCESS_DENIED ? denied : "CreateFileW failed", e);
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
    if ((flags & FS_O_NOFOLLOW) && (!check_nofollow(&h, wp, flags, access, disp, attrs,
            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, err_buf, err_cap) ||
         (parent && !verify_under(h, parent, err_buf, err_cap)))) {
        CloseHandle(h);
        free(wp);
        return -1;
    }
    free(wp);
    FILE_ATTRIBUTE_TAG_INFO ti;
    /* Backup semantics open directories too; for writing, POSIX says EISDIR. */
    if ((flags & (FS_O_WRITE | FS_O_APPEND)) &&
        GetFileInformationByHandleEx(h, FileAttributeTagInfo, &ti, sizeof ti) &&
        (ti.FileAttributes & FILE_ATTRIBUTE_DIRECTORY)) {
        CloseHandle(h);
        set_err(err_buf, err_cap, PION_IOERR_IS_A_DIRECTORY, "open failed: is a directory");
        return -1;
    }
    int64_t handle = (int64_t)(uintptr_t)h & INT64_MAX;
    if (defer_trunc && pion_fs_std_set_len(handle, 0, err_buf, err_cap) != 0) {
        CloseHandle(h);
        return -1;
    }
    return handle;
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

/* Windows synchronous handles advance even for OVERLAPPED offsets, so restore
 * the cursor before returning on either path. `fs.pion` runs these calls one
 * at a time per File, or one would save the cursor another has moved. */
int32_t pion_fs_std_io_at(int64_t h, int64_t offset, void *buf, int32_t len, int32_t writing,
                           char *err_buf, int32_t err_cap) {
    LARGE_INTEGER zero = {0}, saved;
    HANDLE file = to_handle(h);
    if (!SetFilePointerEx(file, zero, &saved, FILE_CURRENT)) {
        set_win_err(err_buf, err_cap, "get position failed", GetLastError());
        return -1;
    }
    OVERLAPPED ov = {0};
    ov.Offset = (DWORD)offset;
    ov.OffsetHigh = (DWORD)((uint64_t)offset >> 32);
    DWORD n = 0;
    BOOL ok = writing ? WriteFile(file, buf, (DWORD)len, &n, &ov)
                      : ReadFile(file, buf, (DWORD)len, &n, &ov);
    DWORD e = ok ? 0 : GetLastError();
    if (!SetFilePointerEx(file, saved, NULL, FILE_BEGIN)) {
        set_win_err(err_buf, err_cap, "restore position failed", GetLastError());
        return -1;
    }
    if (!ok) {
        if (!writing && e == ERROR_HANDLE_EOF) return 0;
        set_win_err(err_buf, err_cap, writing ? "WriteFile failed" : "ReadFile failed", e);
        return -1;
    }
    return (int32_t)n;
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

int32_t pion_fs_std_sync_full(int64_t h, char *err_buf, int32_t err_cap) {
    return pion_fs_std_sync(h, err_buf, err_cap);
}

static DWORD unlock_ranges(int64_t h, int32_t ranges) {
    OVERLAPPED ov;
    memset(&ov, 0, sizeof ov);
    DWORD e = 0;
    if ((ranges & 1) && !UnlockFileEx(to_handle(h), 0, 1, 0, &ov)) e = GetLastError();
    if ((ranges & 2) && !UnlockFileEx(to_handle(h), 0, MAXDWORD, MAXDWORD, &ov)) {
        DWORD other = GetLastError();
        if (other != ERROR_NOT_LOCKED) e = other;
    }
    return e == ERROR_NOT_LOCKED ? ERROR_SUCCESS : e;
}

int32_t pion_fs_std_close(int64_t h, int32_t ranges, char *err_buf, int32_t err_cap) {
    if (h < 0) return 0;
    /* Windows may release the locks of a closed handle lazily: drop ours
     * first so the next holder gets it at once (ERROR_NOT_LOCKED is fine). */
    (void)unlock_ranges(h, ranges);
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

/* ---- shared mappings --------------------------------------------------- */

/* Views start on this boundary (64 KiB), not on a page. */
static int64_t map_granularity(void) {
    SYSTEM_INFO si;
    GetSystemInfo(&si);
    return (int64_t)si.dwAllocationGranularity;
}

static const char step_size[] = "GetFileSizeEx failed";
static const char step_section[] = "CreateFileMappingW failed";
static const char step_view[] = "MapViewOfFile failed";
static const char step_unmap[] = "UnmapViewOfFile failed";

/* See fs_posix.c. The section takes the file's size as it is (maximum size
 * 0), so mapping never grows the file, and the view keeps the section alive
 * after its handle is closed. */
int64_t pion_fs_std_map_shared(int64_t h, int64_t offset, int32_t len, char *err_buf, int32_t err_cap) {
    if (h < 0 || !fs_map_range_ok(offset, len)) {
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, h < 0 ? fs_map_closed : fs_map_range);
        return 0;
    }
    HANDLE file = to_handle(h);
    FILE_STANDARD_INFO si;
    if (GetFileType(file) != FILE_TYPE_DISK ||
        (GetFileInformationByHandleEx(file, FileStandardInfo, &si, sizeof si) && si.Directory)) {
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, fs_map_kind);
        return 0;
    }
    const char *step = step_size;
    DWORD e;
    LARGE_INTEGER size;
    if (!GetFileSizeEx(file, &size)) {
        e = GetLastError();
        goto fail;
    }
    /* An empty file cannot be mapped at all (ERROR_FILE_INVALID). */
    if (size.QuadPart < offset + len) goto too_short;
    step = step_section;
    HANDLE section = CreateFileMappingW(file, NULL, PAGE_READWRITE, 0, 0, NULL);
    if (!section) {
        e = GetLastError();
        if (e == ERROR_FILE_INVALID) goto too_short;
        goto fail;
    }
    int64_t skew = offset & (map_granularity() - 1);
    uint64_t start = (uint64_t)(offset - skew);
    void *p = MapViewOfFile(section, FILE_MAP_READ | FILE_MAP_WRITE, (DWORD)(start >> 32), (DWORD)start,
                            (SIZE_T)(len + skew));
    e = GetLastError();
    CloseHandle(section);
    if (p) return (int64_t)((uintptr_t)p + (uintptr_t)skew);
    step = step_view;
    /* Truncated since the check: a view past the section is access denied. */
    if (GetFileSizeEx(file, &size) && size.QuadPart < offset + len) goto too_short;
fail:
    set_win_err(err_buf, err_cap, step, e);
    return 0;
too_short:
    set_err(err_buf, err_cap, PION_IOERR_UNEXPECTED_EOF, fs_map_short);
    return 0;
}

/* See fs_posix.c. Memory of the paging file, so that it is unmapped like a
 * file. It is all reserved at once: when the system has none left the error is
 * ERROR_COMMITMENT_LIMIT, which `std/ioerr` does not know. */
int64_t pion_fs_std_map_anonymous(int32_t len, char *err_buf, int32_t err_cap) {
    if (!fs_map_range_ok(0, len)) {
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, fs_map_length);
        return 0;
    }
    const char *step = step_section;
    void *p = NULL;
    HANDLE section = CreateFileMappingW(INVALID_HANDLE_VALUE, NULL, PAGE_READWRITE, 0, (DWORD)len, NULL);
    DWORD e = GetLastError();
    if (section) {
        step = step_view;
        p = MapViewOfFile(section, FILE_MAP_READ | FILE_MAP_WRITE, 0, 0, (SIZE_T)len);
        e = GetLastError();
        CloseHandle(section);
    }
    if (!p) set_win_err(err_buf, err_cap, step, e == ERROR_COMMITMENT_LIMIT ? ERROR_NOT_ENOUGH_MEMORY : e);
    return (int64_t)(uintptr_t)p;
}

int32_t pion_fs_std_unmap(int64_t at, int32_t len, char *err_buf, int32_t err_cap) {
    (void)len;
    int64_t skew = at & (map_granularity() - 1);
    if (!UnmapViewOfFile((void *)(uintptr_t)(at - skew))) {
        set_win_err(err_buf, err_cap, step_unmap, GetLastError());
        return -1;
    }
    return 0;
}

/* ---- metadata ---------------------------------------------------------- */

#define FS_EPOCH_DIFF_MS 11644473600000LL

/* Divide before subtracting the epoch so pre-1970 times round down and
 * even the largest unsigned FILETIME fits in signed milliseconds. */
static void split_time(uint64_t ticks, int64_t *ms, int64_t *nsec) {
    *ms = (int64_t)(ticks / 10000) - FS_EPOCH_DIFF_MS;
    *nsec = (int64_t)(ticks % 10000000) * 100;
}

static uint64_t filetime_ticks(FILETIME ft) {
    return ((uint64_t)ft.dwHighDateTime << 32) | ft.dwLowDateTime;
}

static int is_link_tag(DWORD attrs, DWORD tag) {
    return (attrs & FILE_ATTRIBUTE_REPARSE_POINT) &&
           (tag == IO_REPARSE_TAG_SYMLINK || tag == IO_REPARSE_TAG_MOUNT_POINT);
}

static void fill_common(int64_t *out, DWORD attrs, DWORD tag, int64_t size, FILETIME mtime, FILETIME atime) {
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
    split_time(filetime_ticks(mtime), &out[3], &out[9]);
    out[4] = 0;
    out[5] = 0;
    out[6] = 0;
    out[7] = -1;
    out[8] = 0;
    out[10] = 0;
    out[11] = 0;
    split_time(filetime_ticks(atime), &out[12], &out[13]);
    out[14] = (attrs & FILE_ATTRIBUTE_REPARSE_POINT) ? (int32_t)tag : 0;
    out[15] = (attrs & FILE_ATTRIBUTE_DIRECTORY) != 0;
}

static int fill_from_handle(HANDLE h, int64_t *out, DWORD *err) {
    BY_HANDLE_FILE_INFORMATION bi;
    if (!GetFileInformationByHandle(h, &bi)) {
        DWORD ft = GetFileType(h);
        if (ft == FILE_TYPE_CHAR || ft == FILE_TYPE_PIPE) {
            FILETIME z = {0, 0};
            fill_common(out, FILE_ATTRIBUTE_DEVICE, 0, 0, z, z);
            out[3] = out[12] = 0;
            return 1;
        }
        *err = GetLastError();
        return 0;
    }
    FILE_ATTRIBUTE_TAG_INFO ti;
    DWORD tag = 0;
    if (bi.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) {
        /* An unknown tag must not masquerade as an ordinary entry. */
        if (!GetFileInformationByHandleEx(h, FileAttributeTagInfo, &ti, sizeof ti)) {
            *err = GetLastError();
            return 0;
        }
        tag = ti.ReparseTag;
    }
    int64_t size = ((int64_t)bi.nFileSizeHigh << 32) | (int64_t)bi.nFileSizeLow;
    DWORD attrs = bi.dwFileAttributes;
    int is_disk = GetFileType(h) == FILE_TYPE_DISK;
    if (!is_disk) attrs |= FILE_ATTRIBUTE_DEVICE;
    fill_common(out, attrs, tag, size, bi.ftLastWriteTime, bi.ftLastAccessTime);
    /* Character devices and pipes keep fill_common's 0 for dev / ino / nlink. */
    if (is_disk) {
        FILE_BASIC_INFO basic;
        if (GetFileInformationByHandleEx(h, FileBasicInfo, &basic, sizeof basic) && basic.ChangeTime.QuadPart > 0) {
            split_time((uint64_t)basic.ChangeTime.QuadPart, &out[10], &out[11]);
        }
        out[4] = (int64_t)bi.dwVolumeSerialNumber;
        out[5] = ((int64_t)bi.nFileIndexHigh << 32) | (int64_t)bi.nFileIndexLow;
        out[6] = (int64_t)bi.nNumberOfLinks;
    }
    return 1;
}

/* Whether `e` is the error `ioerr` calls NotFound. */
static int is_missing(DWORD e) {
    return pion_ioerr_kind_from_win32((uint32_t)e) == PION_IOERR_NOT_FOUND;
}

/* See fs_posix.c. */
int32_t pion_fs_std_stat(const char *path, int32_t len, int32_t mode, int64_t *out,
                         char *err_buf, int32_t err_cap) {
    int64_t unused[16];
    if (!out) out = unused;
    int follow = mode & FS_STAT_FOLLOW;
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
        int32_t below = e == ERROR_PATH_NOT_FOUND ? wpath_not_found_kind(wp) : -1;
        free(wp);
        if ((mode & FS_STAT_TRY) && below < 0 && is_missing(e)) return FS_STAT_MISSING;
        set_win_err(err_buf, err_cap, follow ? "stat failed" : "lstat failed", e);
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
    fill_common(out, fd.dwFileAttributes, follow ? 0 : fd.dwReserved0, size, fd.ftLastWriteTime, fd.ftLastAccessTime);
    return 0;
}

int32_t pion_fs_std_fchmod(int64_t h, int32_t mode, char *err_buf, int32_t err_cap) {
    (void)mode;
    if (h < 0) {
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, "file_set_permissions: file is closed");
        return -1;
    }
    return 0;
}

int32_t pion_fs_std_sync_dir(const char *path, int32_t len, char *err_buf, int32_t err_cap) {
    int64_t meta[16];
    if (pion_fs_std_stat(path, len, 1, meta, err_buf, err_cap) != 0) return -1;
    if (meta[0] != FS_K_DIR) {
        set_err(err_buf, err_cap, PION_IOERR_NOT_A_DIRECTORY, "sync_dir: not a directory");
        return -1;
    }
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

/* Resolves `wp` (when it exists and may be a reparse point) to whether its
 * target is a real directory: 1 if directory (or link to directory), 0 if
 * non-directory or dangling link. */
static int wpath_target_is_dir(const WCHAR *wp) {
    DWORD a = GetFileAttributesW(wp);
    if (a == INVALID_FILE_ATTRIBUTES) return 0;
    if (!(a & FILE_ATTRIBUTE_REPARSE_POINT)) {
        return (a & FILE_ATTRIBUTE_DIRECTORY) != 0;
    }
    HANDLE h = CreateFileW(wp, FILE_READ_ATTRIBUTES,
                           FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL,
                           OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, NULL);
    if (h == INVALID_HANDLE_VALUE) return 0;
    FILE_ATTRIBUTE_TAG_INFO ti;
    int is_dir = GetFileInformationByHandleEx(h, FileAttributeTagInfo, &ti, sizeof ti) &&
                 (ti.FileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0;
    CloseHandle(h);
    return is_dir;
}

int32_t pion_fs_std_mkdir_mode(const char *path, int32_t len, int32_t mode, char *err_buf, int32_t err_cap) {
    WCHAR *wp = wpath(path, len, err_buf, err_cap);
    if (!wp) return -1;
    if (mode < 0 || mode > 07777) {
        free(wp);
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, "mode must be within 0..0o7777");
        return -1;
    }
    PSECURITY_DESCRIPTOR owner_sd = NULL;
    SECURITY_ATTRIBUTES sa;
    LPSECURITY_ATTRIBUTES lpsa = NULL;
    if ((mode & 077) == 0) {
        DWORD se = 0;
        if (!pion_win_sddl_alloc_sd(1, &owner_sd, &se)) {
            free(wp);
            set_win_err(err_buf, err_cap, "owner-only security descriptor failed", se);
            return -1;
        }
        memset(&sa, 0, sizeof(sa));
        sa.nLength = sizeof(sa);
        sa.lpSecurityDescriptor = owner_sd;
        sa.bInheritHandle = FALSE;
        lpsa = &sa;
    }
    int32_t rc = 0;
    if (!CreateDirectoryW(wp, lpsa)) {
        DWORD e = GetLastError();
        if (e == ERROR_ALREADY_EXISTS && wpath_target_is_dir(wp)) {
            rc = 1;
        } else {
            set_win_err(err_buf, err_cap, "CreateDirectoryW failed", e);
            fix_below_file(err_buf, err_cap, wp, e);
            rc = -1;
        }
    }
    if (owner_sd) LocalFree(owner_sd);
    free(wp);
    return rc;
}

/* Milliseconds between 1601-01-01 (FILETIME epoch) and 1970-01-01.
 * `ms <= -FS_EPOCH_DIFF_MS` is rejected so `ticks` is always >= 10000 (> 0)
 * and never hits NT's 0-means-unchanged sentinel in SetFileTime. */
#define FS_MAX_UNIX_MS ((INT64_MAX / 10000LL) - FS_EPOCH_DIFF_MS)

static int ms_to_filetime(int64_t ms, FILETIME *ft) {
    if (ms <= -FS_EPOCH_DIFF_MS || ms > FS_MAX_UNIX_MS) return 0;
    uint64_t ticks = (uint64_t)(ms + FS_EPOCH_DIFF_MS) * 10000ULL;
    ft->dwLowDateTime = (DWORD)(ticks & 0xFFFFFFFFULL);
    ft->dwHighDateTime = (DWORD)(ticks >> 32);
    return 1;
}

int32_t pion_fs_std_hard_link(const char *src, int32_t slen, const char *dst, int32_t dlen,
                               char *err_buf, int32_t err_cap) {
    WCHAR *s = wpath(src, slen, err_buf, err_cap);
    if (!s) return -1;
    WCHAR *d = wpath(dst, dlen, err_buf, err_cap);
    if (!d) {
        free(s);
        return -1;
    }
    BOOL ok = CreateHardLinkW(d, s, NULL);
    if (!ok) set_win_err(err_buf, err_cap, "CreateHardLinkW failed", GetLastError());
    free(d);
    free(s);
    return ok ? 0 : -1;
}

static int32_t set_path_times(WCHAR *wp, FILETIME aft, FILETIME mft, DWORD flags,
                              char *err_buf, int32_t err_cap) {
    HANDLE h = CreateFileW(wp, FILE_WRITE_ATTRIBUTES,
                           FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL,
                           OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS | flags, NULL);
    if (h == INVALID_HANDLE_VALUE) {
        DWORD e = GetLastError();
        set_win_err(err_buf, err_cap, "open failed", e);
        fix_below_file(err_buf, err_cap, wp, e);
        free(wp);
        return -1;
    }
    free(wp);
    BOOL ok = SetFileTime(h, NULL, &aft, &mft);
    DWORD e = ok ? 0 : GetLastError();
    CloseHandle(h);
    if (!ok) {
        set_win_err(err_buf, err_cap, "SetFileTime failed", e);
        return -1;
    }
    return 0;
}

int32_t pion_fs_std_utimes_nofollow_now(const char *path, int32_t len, char *err_buf, int32_t err_cap) {
    WCHAR *wp = wpath(path, len, err_buf, err_cap);
    if (!wp) return -1;
    FILETIME now;
    GetSystemTimeAsFileTime(&now);
    return set_path_times(wp, now, now, FILE_FLAG_OPEN_REPARSE_POINT, err_buf, err_cap);
}

int32_t pion_fs_std_set_times(const char *path, int32_t len, int32_t nofollow, int64_t atime_ms, int64_t mtime_ms,
                              char *err_buf, int32_t err_cap) {
    WCHAR *wp = wpath(path, len, err_buf, err_cap);
    if (!wp) return -1;
    FILETIME aft, mft;
    if (!ms_to_filetime(atime_ms, &aft) || !ms_to_filetime(mtime_ms, &mft)) {
        free(wp);
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, "set_times: timestamp out of range");
        return -1;
    }
    return set_path_times(wp, aft, mft, nofollow ? FILE_FLAG_OPEN_REPARSE_POINT : 0, err_buf, err_cap);
}

int32_t pion_fs_file_set_times(int64_t handle, int64_t atime, int64_t mtime, char *err, int32_t cap) {
    FILETIME aft, mft;
    if (!ms_to_filetime(atime, &aft) || !ms_to_filetime(mtime, &mft)) {
        set_err(err, cap, PION_IOERR_INVALID_INPUT, "file_set_times: timestamp out of range");
        return -1;
    }
    if (SetFileTime((HANDLE)(intptr_t)handle, NULL, &aft, &mft)) return 0;
    set_win_err(err, cap, "SetFileTime failed", GetLastError());
    return -1;
}

/* Zero means "leave unchanged". Bound the sum before multiplying, including
 * the fraction in the last representable second. */
static int ns_to_filetime(int64_t sec, int32_t nsec, FILETIME *ft) {
    const int64_t epoch = FS_EPOCH_DIFF_MS / 1000;
    if ((uint32_t)nsec >= 1000000000u || sec < -epoch) return 0;
    int64_t frac = nsec / 100;
    if (sec > (INT64_MAX - frac) / 10000000 - epoch) return 0;
    uint64_t ticks = (uint64_t)(sec + epoch) * 10000000ULL + frac;
    if (!ticks) return 0;
    ft->dwLowDateTime = (DWORD)ticks;
    ft->dwHighDateTime = (DWORD)(ticks >> 32);
    return 1;
}

int32_t pion_fs_std_set_times_ns(const char *path, int32_t len, int32_t nofollow,
                                 int64_t as, int32_t an, int64_t ms, int32_t mn, char *err, int32_t cap) {
    FILETIME aft, mft;
    if (!ns_to_filetime(as, an, &aft) || !ns_to_filetime(ms, mn, &mft)) {
        set_err(err, cap, PION_IOERR_INVALID_INPUT, "set_times_ns: timestamp out of range");
        return -1;
    }
    WCHAR *wp = wpath(path, len, err, cap);
    if (!wp) return -1;
    return set_path_times(wp, aft, mft, nofollow ? FILE_FLAG_OPEN_REPARSE_POINT : 0, err, cap);
}

int32_t pion_fs_file_set_times_ns(int64_t handle, int64_t as, int32_t an, int64_t ms, int32_t mn,
                                  char *err, int32_t cap) {
    FILETIME aft, mft;
    if (!ns_to_filetime(as, an, &aft) || !ns_to_filetime(ms, mn, &mft)) {
        set_err(err, cap, PION_IOERR_INVALID_INPUT, "file_set_times_ns: timestamp out of range");
        return -1;
    }
    if (SetFileTime(to_handle(handle), NULL, &aft, &mft)) return 0;
    set_win_err(err, cap, "SetFileTime failed", GetLastError());
    return -1;
}

int32_t pion_fs_std_reflink(const char *src, int32_t slen, const char *dst, int32_t dlen, char *err, int32_t cap) {
    WCHAR *source = wpath(src, slen, err, cap);
    if (!source) return -1;
    free(source);
    WCHAR *target = wpath(dst, dlen, err, cap);
    if (!target) return -1;
    free(target);
    set_err(err, cap, PION_IOERR_UNSUPPORTED, "unsupported: reflink");
    return -1;
}

int32_t pion_fs_file_reflink(int64_t dst, int64_t src, char *err, int32_t cap) {
    (void)dst;
    (void)src;
    set_err(err, cap, PION_IOERR_UNSUPPORTED, "unsupported: file_reflink");
    return -1;
}

int32_t pion_fs_dir_reflink_file(int64_t src, int64_t parent, const char *name, char *err, int32_t cap) {
    (void)src;
    (void)parent;
    (void)name;
    set_err(err, cap, PION_IOERR_UNSUPPORTED, "unsupported: dir_reflink_file");
    return -1;
}

int32_t pion_fs_file_has_extra_metadata(int64_t handle, char *err, int32_t cap) {
    (void)handle;
    set_err(err, cap, PION_IOERR_UNSUPPORTED, "unsupported: file_has_extra_metadata");
    return -1;
}

static int64_t clamp_u64_i64(uint64_t v) {
    return v > (uint64_t)INT64_MAX ? INT64_MAX : (int64_t)v;
}

/* Queries GetDiskFreeSpaceExW for the volume containing an opened handle `h`
 * (following symlinks / mount points / UNC shares via GetFinalPathNameByHandleW
 * + GetVolumePathNameW, falling back to parent directory if GetVolumePathNameW
 * fails). Returns 1 on success, 0 on failure (leaving `*err` updated if a
 * Win32 call failed). */
static int disk_free_from_handle(HANDLE h, ULARGE_INTEGER *avail, ULARGE_INTEGER *total,
                                 ULARGE_INTEGER *free_bytes, DWORD *err) {
    DWORD cap = 260;
    WCHAR *wbuf = NULL;
    DWORD n = 0;
    for (;;) {
        WCHAR *nb = (WCHAR *)realloc(wbuf, (size_t)cap * sizeof(WCHAR));
        if (!nb) {
            free(wbuf);
            *err = ERROR_NOT_ENOUGH_MEMORY;
            return 0;
        }
        wbuf = nb;
        n = GetFinalPathNameByHandleW(h, wbuf, cap, FILE_NAME_NORMALIZED);
        if (n == 0) {
            *err = GetLastError();
            free(wbuf);
            return 0;
        }
        if (n < cap) break;
        if (n > (1u << 20)) {
            free(wbuf);
            return 0;
        }
        cap = n + 1;
    }
    WCHAR *src = wbuf;
    DWORD slen = n;
    if (slen >= 8 && memcmp(src, L"\\\\?\\UNC\\", 8 * sizeof(WCHAR)) == 0) {
        src += 6;
        slen -= 6;
        src[0] = L'\\';
    } else if (slen >= 4 && memcmp(src, L"\\\\?\\", 4 * sizeof(WCHAR)) == 0) {
        src += 4;
        slen -= 4;
    }
    int ok = 0;
    DWORD vcap = slen + 2;
    if (vcap < MAX_PATH + 2) vcap = MAX_PATH + 2;
    WCHAR *vol = (WCHAR *)malloc((size_t)vcap * sizeof(WCHAR));
    if (vol) {
        if (GetVolumePathNameW(src, vol, vcap) && GetDiskFreeSpaceExW(vol, avail, total, free_bytes)) {
            ok = 1;
        }
        free(vol);
    }
    if (!ok) {
        /* Fallback: parent directory (with trailing backslash). */
        DWORD p = slen;
        while (p > 0 && src[p - 1] != L'\\' && src[p - 1] != L'/') p--;
        if (p > 0) {
            src[p] = L'\0';
            if (GetDiskFreeSpaceExW(src, avail, total, free_bytes)) {
                ok = 1;
            } else {
                *err = GetLastError();
            }
        }
    }
    free(wbuf);
    return ok;
}

/* `out` (3 x int64): available_bytes, free_bytes, total_bytes. */
int32_t pion_fs_std_disk_free(const char *path, int32_t len, int64_t *out,
                              char *err_buf, int32_t err_cap) {
    WCHAR *wp = wpath(path, len, err_buf, err_cap);
    if (!wp) return -1;
    ULARGE_INTEGER avail, total, free_bytes;
    int ok = GetDiskFreeSpaceExW(wp, &avail, &total, &free_bytes) ? 1 : 0;
    DWORD e = ok ? 0 : GetLastError();
    int has_trailing_sep = (len > 0 && (path[len - 1] == '/' || path[len - 1] == '\\'));
    if (!ok && !has_trailing_sep) {
        HANDLE h = CreateFileW(wp, 0, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                               NULL, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, NULL);
        if (h != INVALID_HANDLE_VALUE) {
            DWORD fe = e;
            ok = disk_free_from_handle(h, &avail, &total, &free_bytes, &fe);
            CloseHandle(h);
            if (!ok) e = fe;
        }
    }
    if (!ok) {
        set_win_err(err_buf, err_cap, "GetDiskFreeSpaceExW failed", e);
        fix_below_file(err_buf, err_cap, wp, e);
        free(wp);
        return -1;
    }
    free(wp);
    out[0] = clamp_u64_i64((uint64_t)avail.QuadPart);
    out[1] = clamp_u64_i64((uint64_t)free_bytes.QuadPart);
    out[2] = clamp_u64_i64((uint64_t)total.QuadPart);
    return 0;
}

int32_t pion_fs_std_rmdir(const char *path, int32_t len, char *err_buf, int32_t err_cap) {
    return delete_path(path, len, 1, err_buf, err_cap);
}

int32_t pion_fs_std_unlink(const char *path, int32_t len, char *err_buf, int32_t err_cap) {
    return delete_path(path, len, 0, err_buf, err_cap);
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

static char *list_wide(WCHAR *wp, int32_t format, int64_t *len_out, char *err_buf, int32_t err_cap);

char *pion_fs_std_read_dir(const char *path, int32_t len, int32_t format, int64_t *len_out,
                           char *err_buf, int32_t err_cap) {
    WCHAR *wp = wpath(path, len, err_buf, err_cap);
    if (!wp) return NULL;
    return list_wide(wp, format, len_out, err_buf, err_cap);
}

static char *list_wide(WCHAR *wp, int32_t format, int64_t *len_out, char *err_buf, int32_t err_cap) {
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
    DirList list = {0};
    int fail = 0;
    DWORD ferr = 0;
    do {
        if (is_dot(fd.cFileName)) continue;
        char name[3 * MAX_PATH];
        if (!WideCharToMultiByte(CP_UTF8, 0, fd.cFileName, -1, name, sizeof name, NULL, NULL)) {
            ferr = GetLastError();
            fail = 1;
            break;
        }
        int kind = FS_K_FILE;
        if (format != LIST_NAMES) {
            if (is_link_tag(fd.dwFileAttributes, fd.dwReserved0) ||
                (format == LIST_META && (fd.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) &&
                 (fd.dwReserved0 & 0x20000000u))) kind = FS_K_LINK;
            else if (fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) kind = FS_K_DIR;
        }
        if (!list_append(&list, format, name, kind, 0)) {
            fail = 1;
            break;
        }
    } while (FindNextFileW(fh, &fd));
    if (!fail) {
        ferr = GetLastError();
        if (ferr != ERROR_NO_MORE_FILES) fail = 1;
        else ferr = 0;
    }
    FindClose(fh);
    char *out = fail ? NULL : list_finish(&list, format, len_out);
    if (!out) {
        free(list.data);
        if (ferr) set_win_err(err_buf, err_cap, "read_dir failed", ferr);
        else set_err(err_buf, err_cap, PION_IOERR_OUT_OF_MEMORY, "read_dir: out of memory");
    }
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
        set_win_err_at(err_buf, err_cap, "directory tree deeper than 4096 levels", wp, ERROR_CANT_RESOLVE_FILENAME);
        return -1;
    }
    HANDLE h = open_entry(wp);
    if (h == INVALID_HANDLE_VALUE) {
        DWORD e = GetLastError();
        /* A missing path is done, but `f\x` below a file is not missing
         * (POSIX `lstat` says ENOTDIR). */
        int32_t below = depth == 0 && e == ERROR_PATH_NOT_FOUND ? wpath_not_found_kind(wp) : -1;
        if (is_not_found(e) && below < 0) return 0;
        set_win_err_at(err_buf, err_cap, "open failed", wp, e);
        if (below >= 0) pion_ioerr_tag(err_buf, err_cap, below, (int64_t)e);
        return -1;
    }
    if (handle_is_real_dir(h)) {
        WCHAR *pat = join_star(wp);
        if (!pat) {
            CloseHandle(h);
            set_err(err_buf, err_cap, PION_IOERR_OUT_OF_MEMORY, "out of memory");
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
                    set_win_err_at(err_buf, err_cap, "FindFirstFileExW failed", wp, e);
                    rc = -1;
                }
                break;
            }
            do {
                if (is_dot(fd.cFileName)) continue;
                seen++;
                WCHAR *child = join_child(wp, fd.cFileName);
                if (!child) {
                    set_err(err_buf, err_cap, PION_IOERR_OUT_OF_MEMORY, "out of memory");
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
                    set_win_err_at(err_buf, err_cap, "FindNextFileW failed", wp, e);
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
        set_win_err_at(err_buf, err_cap, "delete failed", wp, e);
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

/* Hold the final entry without delete sharing while CopyFileW opens it. */
static HANDLE copy_source(const WCHAR *path, char *err, int32_t cap) {
    HANDLE h = CreateFileW(path, FILE_READ_ATTRIBUTES, FILE_SHARE_READ | FILE_SHARE_WRITE, NULL,
                           OPEN_EXISTING, FILE_FLAG_OPEN_REPARSE_POINT | FILE_FLAG_BACKUP_SEMANTICS, NULL);
    if (h == INVALID_HANDLE_VALUE) {
        DWORD e = GetLastError();
        set_win_err(err, cap, "copy: open source failed", e);
        fix_below_file(err, cap, path, e);
        return h;
    }
    FILE_ATTRIBUTE_TAG_INFO ti;
    if (GetFileType(h) != FILE_TYPE_DISK) {
        set_err(err, cap, PION_IOERR_INVALID_INPUT, "copy: expected a disk file");
    } else if (!GetFileInformationByHandleEx(h, FileAttributeTagInfo, &ti, sizeof ti)) {
        set_win_err(err, cap, "copy: source attributes failed", GetLastError());
    } else if (reject_reparse(0, &ti)) {
        set_err(err, cap, PION_IOERR_FILESYSTEM_LOOP, "copy: refused a source link");
    } else if (ti.FileAttributes & FILE_ATTRIBUTE_DIRECTORY) {
        set_err(err, cap, PION_IOERR_IS_A_DIRECTORY, "copy: source is a directory");
    } else {
        return h;
    }
    CloseHandle(h);
    return INVALID_HANDLE_VALUE;
}

/* `CopyFileW` (contents, attributes incl. read-only, timestamps). */
int64_t pion_fs_std_copy_file(const char *src, int32_t slen, const char *dst, int32_t dlen, int32_t exclusive,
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
    HANDLE source = INVALID_HANDLE_VALUE;
    if (exclusive) {
        source = copy_source(ws, err_buf, err_cap);
        if (source == INVALID_HANDLE_VALUE) goto done;
        /* Reject even dangling links before CopyFileW can resolve them.
         * TRUE below still arbitrates concurrent creators. */
        if (GetFileAttributesW(wd) != INVALID_FILE_ATTRIBUTES) {
            set_win_err(err_buf, err_cap, "copy: destination exists", ERROR_FILE_EXISTS);
            goto done;
        }
    } else if (!GetFileAttributesExW(ws, GetFileExInfoStandard, &ad)) {
        DWORD e = GetLastError();
        set_win_err(err_buf, err_cap, "copy: source failed", e);
        fix_below_file(err_buf, err_cap, ws, e);
        goto done;
    } else if (ad.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) {
        set_err(err_buf, err_cap, PION_IOERR_IS_A_DIRECTORY, "copy: source is not a regular file");
        goto done;
    } else if (same_file(ws, wd)) {
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, "copy: source and destination are the same file");
        goto done;
    }
    if (!CopyFileW(ws, wd, exclusive ? TRUE : FALSE)) {
        DWORD e = GetLastError();
        set_win_err(err_buf, err_cap, "CopyFileW failed", e);
        if (exclusive) {
            if (e == ERROR_ACCESS_DENIED && GetFileAttributesW(wd) != INVALID_FILE_ATTRIBUTES)
                pion_ioerr_tag(err_buf, err_cap, PION_IOERR_ALREADY_EXISTS, (int64_t)e);
        } else if ((e == ERROR_ACCESS_DENIED || e == ERROR_FILE_EXISTS || e == ERROR_ALREADY_EXISTS) && wpath_is_dir(wd)) {
            pion_ioerr_tag(err_buf, err_cap, PION_IOERR_IS_A_DIRECTORY, (int64_t)e);
        }
        fix_below_file(err_buf, err_cap, wd, e);
    } else if (!GetFileAttributesExW(wd, GetFileExInfoStandard, &ad)) {
        set_win_err(err_buf, err_cap, "copy: destination stat failed", GetLastError());
        if (exclusive && !DeleteFileW(wd) && GetLastError() == ERROR_ACCESS_DENIED) {
            SetFileAttributesW(wd, FILE_ATTRIBUTE_NORMAL);
            DeleteFileW(wd);
        }
    } else {
        rc = ((int64_t)ad.nFileSizeHigh << 32) | (int64_t)ad.nFileSizeLow;
    }
done:
    if (source != INVALID_HANDLE_VALUE) CloseHandle(source);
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

static WCHAR *final_path(HANDLE h) {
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
    return wbuf;
}

static wchar_t *canon_final_path(HANDLE h, wchar_t **src_out, DWORD *slen_out) {
    wchar_t *wbuf = final_path(h);
    if (!wbuf) return NULL;
    wchar_t *src = wbuf;
    DWORD slen = (DWORD)wcslen(wbuf);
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

char *pion_fs_std_canonicalize_existing(const char *path, int32_t len, char *err_buf, int32_t err_cap) {
    WCHAR *wp = wpath(path, len, err_buf, err_cap);
    if (!wp) return NULL;
    HANDLE h = CreateFileW(wp, 0, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                           NULL, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, NULL);
    if (h == INVALID_HANDLE_VALUE) {
        DWORD e = GetLastError();
        set_win_err(err_buf, err_cap, "canonicalize_existing failed", e);
        fix_below_file(err_buf, err_cap, wp, e);
        free(wp);
        return NULL;
    }
    free(wp);
    WCHAR *src;
    DWORD slen;
    SetLastError(0);
    WCHAR *base = canon_final_path(h, &src, &slen);
    char *out = base ? canon_wide_to_cstr(src, slen) : NULL;
    if (!out) {
        DWORD e = GetLastError();
        set_win_err(err_buf, err_cap, "canonicalize_existing failed", e ? e : ERROR_NOT_ENOUGH_MEMORY);
    }
    free(base);
    CloseHandle(h);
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

/* `LockFileEx` on byte 0 (range 1) or the entire file (range 2); the kernel releases
 * it when the handle closes or the holder dies. 0 acquired, 1 held by
 * someone else (non-blocking only), -1 error. */
int32_t pion_fs_std_lock(int64_t h, int32_t ranges, int32_t shared, int32_t nonblock, char *err_buf, int32_t err_cap) {
    if (h < 0) {
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, "lock: file is closed");
        return -1;
    }
    OVERLAPPED ov;
    memset(&ov, 0, sizeof ov);
    DWORD fl = (shared ? 0 : LOCKFILE_EXCLUSIVE_LOCK) | (nonblock ? LOCKFILE_FAIL_IMMEDIATELY : 0);
    if (LockFileEx(to_handle(h), fl, 0, ranges == 2 ? MAXDWORD : 1, ranges == 2 ? MAXDWORD : 0, &ov)) return 0;
    DWORD e = GetLastError();
    if (nonblock && (e == ERROR_LOCK_VIOLATION || e == ERROR_IO_PENDING)) return 1;
    set_win_err(err_buf, err_cap, "LockFileEx failed", e);
    return -1;
}

int32_t pion_fs_std_unlock(int64_t h, int32_t ranges, char *err_buf, int32_t err_cap) {
    if (h < 0) {
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, "unlock: file is closed");
        return -1;
    }
    DWORD e = unlock_ranges(h, ranges);
    if (e) {
        set_win_err(err_buf, err_cap, "UnlockFileEx failed", e);
        return -1;
    }
    return 0;
}

static int win_lock_range(int64_t h, int64_t offset, int64_t len, OVERLAPPED *ov,
                          uint64_t *span, char *err_buf, int32_t err_cap) {
    if (h < 0 || !fs_normalize_lock_range(&offset, &len)) {
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT,
                h < 0 ? "range lock: file is closed" : "invalid lock range");
        return 0;
    }
    *ov = (OVERLAPPED){ 0 };
    ov->Offset = (DWORD)offset;
    ov->OffsetHigh = (DWORD)((uint64_t)offset >> 32);
    /* Like the whole-file lock, include any future growth past EOF. */
    *span = len == 0 ? UINT64_MAX - (uint64_t)offset : (uint64_t)len;
    return 1;
}

int32_t pion_fs_std_lock_range(int64_t h, int64_t offset, int64_t len, int32_t shared,
                               int32_t nonblock, char *err_buf, int32_t err_cap) {
    OVERLAPPED ov;
    uint64_t span;
    if (!win_lock_range(h, offset, len, &ov, &span, err_buf, err_cap)) return -1;
    DWORD flags = (shared ? 0 : LOCKFILE_EXCLUSIVE_LOCK) | (nonblock ? LOCKFILE_FAIL_IMMEDIATELY : 0);
    /* File uses synchronous handles, so a blocking request waits in LockFileEx. */
    if (LockFileEx(to_handle(h), flags, 0, (DWORD)span, (DWORD)(span >> 32), &ov)) return 0;
    DWORD e = GetLastError();
    if (nonblock && (e == ERROR_LOCK_VIOLATION || e == ERROR_IO_PENDING)) return 1;
    set_win_err(err_buf, err_cap, "LockFileEx failed", e);
    return -1;
}

int32_t pion_fs_std_unlock_range(int64_t h, int64_t offset, int64_t len, char *err_buf, int32_t err_cap) {
    OVERLAPPED ov;
    uint64_t span;
    if (!win_lock_range(h, offset, len, &ov, &span, err_buf, err_cap)) return -1;
    if (UnlockFileEx(to_handle(h), 0, (DWORD)span, (DWORD)(span >> 32), &ov)) return 0;
    set_win_err(err_buf, err_cap, "UnlockFileEx failed", GetLastError());
    return -1;
}

int32_t pion_fs_std_lock_owner_range(int64_t h, int64_t offset, int64_t len, int32_t shared,
                                    int64_t *out_pid, char *err_buf, int32_t err_cap) {
    (void)shared;
    (void)out_pid;
    if (h < 0 || !fs_normalize_lock_range(&offset, &len)) {
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT,
                h < 0 ? "range lock: file is closed" : "invalid lock range");
    } else {
        set_err(err_buf, err_cap, PION_IOERR_UNSUPPORTED, "unsupported: lock_owner_range");
    }
    return -1;
}

int32_t pion_fs_std_lock_owner_range_kind(int64_t h, int64_t offset, int64_t len, int32_t shared,
                                         int64_t *out_pid, char *err_buf, int32_t err_cap) {
    (void)shared;
    (void)out_pid;
    if (h < 0 || !fs_normalize_lock_range(&offset, &len)) {
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT,
                h < 0 ? "range lock: file is closed" : "invalid lock range");
    } else {
        set_err(err_buf, err_cap, PION_IOERR_UNSUPPORTED, "unsupported: lock_owner_range_kind");
    }
    return -1;
}

int32_t pion_fs_std_mark_lock_owner(int64_t h, char *err_buf, int32_t err_cap) {
    if (h < 0) {
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, "mark_lock_owner: file is closed");
    } else {
        set_err(err_buf, err_cap, PION_IOERR_UNSUPPORTED, "unsupported: mark_lock_owner");
    }
    return -1;
}

int32_t pion_fs_std_lock_owner(int64_t h, int64_t *out_pid, char *err_buf, int32_t err_cap) {
    (void)out_pid;
    if (h < 0) {
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, "lock_owner: file is closed");
    } else {
        set_err(err_buf, err_cap, PION_IOERR_UNSUPPORTED, "unsupported: lock_owner");
    }
    return -1;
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

/* FileRenameInfoEx on the opened entry (POSIX semantics, read-only target
 * replaced), else `MoveFileExW(MOVEFILE_REPLACE_EXISTING)`; both without
 * copying: an existing file `to` is replaced atomically, another volume is
 * ERROR_NOT_SAME_DEVICE (CrossesDevices), never a silent copy. A directory
 * replaces an empty directory through FileRenameInfoEx (as POSIX); only the
 * MoveFileExW fallback refuses that (AlreadyExists). Failures are reported
 * as POSIX `rename` would: a file onto a directory IsADirectory, a directory
 * onto a file NotADirectory (checked first), onto a non-empty directory
 * DirectoryNotEmpty, into its own subtree InvalidInput. */
static int rename_handle(HANDLE h, const WCHAR *wto, int replace, DWORD *err, char what[FS_DENIED_CTX_CAP]);

/* `replace` 0: `rename_noreplace` (no REPLACE_IF_EXISTS / no
 * MOVEFILE_REPLACE_EXISTING: the filesystem refuses an existing target in the
 * same step it renames, ERROR_ALREADY_EXISTS / ERROR_FILE_EXISTS). */
static int32_t rename_impl(const char *from, int32_t flen, const char *to, int32_t tlen, int replace,
                           char *err_buf, int32_t err_cap) {
    WCHAR *wf = wpath(from, flen, err_buf, err_cap);
    if (!wf) return -1;
    WCHAR *wt = wpath(to, tlen, err_buf, err_cap);
    if (!wt) {
        free(wf);
        return -1;
    }
    int32_t rc = 0;
    /* MoveFileExW(REPLACE_EXISTING) puts a directory over an existing file;
     * POSIX rename refuses that (ENOTDIR): check first. */
    if (replace && wpath_real_dir(wf) == 1 && wpath_real_dir(wt) == 0) {
        set_err(err_buf, err_cap, PION_IOERR_NOT_A_DIRECTORY, "rename failed: the target is not a directory");
        free(wf);
        free(wt);
        return -1;
    }
    /* Rust's `fs::rename`: rename the opened entry itself (a link is not
     * followed) with FileRenameInfoEx and POSIX semantics, so a read-only
     * target or one others hold open with delete sharing is replaced as on
     * POSIX; where that information class is missing (before Windows 10
     * 1607, FAT) or refused, fall back to MoveFileExW by name. Never
     * MOVEFILE_COPY_ALLOWED: another volume stays ERROR_NOT_SAME_DEVICE. */
    DWORD e = 0;
    int renamed = 0; /* e came from the rename itself, not from opening the source */
    char what[FS_DENIED_CTX_CAP] = "rename failed";
    HANDLE h = CreateFileW(wf, DELETE | FILE_READ_ATTRIBUTES, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                           NULL, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT, NULL);
    int open_failed = h == INVALID_HANDLE_VALUE;
    if (open_failed) {
        e = GetLastError();
    } else {
        WCHAR *full = long_path_ex(_wcsdup(wt), 1);
        if (!full) {
            e = ERROR_NOT_ENOUGH_MEMORY;
        } else if (!rename_handle(h, full, replace, &e, what)) {
            renamed = 1;
            if (e == ERROR_INVALID_PARAMETER || e == ERROR_NOT_SUPPORTED || e == ERROR_INVALID_FUNCTION) {
                CloseHandle(h);
                h = INVALID_HANDLE_VALUE;
                e = MoveFileExW(wf, wt, replace ? MOVEFILE_REPLACE_EXISTING : 0) ? 0 : GetLastError();
                snprintf(what, sizeof what, "MoveFileExW failed");
            }
        } else {
            e = 0;
        }
        free(full);
        if (h != INVALID_HANDLE_VALUE) CloseHandle(h);
    }
    /* Without replacing: a name collision the rename itself reported is
     * AlreadyExists; any other failure (opening the source included) is
     * reported with the system's own code and its generic kind, with none of
     * the refinements `rename` makes below. */
    if (e != 0 && !replace) {
        if (open_failed) snprintf(what, sizeof what, "rename failed: opening the source failed");
        set_win_err(err_buf, err_cap, what, e);
        if (renamed && (e == ERROR_ALREADY_EXISTS || e == ERROR_FILE_EXISTS))
            pion_ioerr_tag(err_buf, err_cap, PION_IOERR_ALREADY_EXISTS, (int64_t)e);
        rc = -1;
    } else if (e != 0) {
        set_win_err(err_buf, err_cap, what, e);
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
        } else if (e == ERROR_PATH_NOT_FOUND || e == ERROR_FILE_NOT_FOUND || e == ERROR_INVALID_PARAMETER) {
            /* Which side is missing, as POSIX would say it (ENOTDIR / ELOOP);
             * a target below a file (`f\y`) is ERROR_INVALID_PARAMETER. */
            if (fdir < 0) fix_below_file(err_buf, err_cap, wf, ERROR_PATH_NOT_FOUND);
            else fix_below_file(err_buf, err_cap, wt, ERROR_PATH_NOT_FOUND);
        }
        rc = -1;
    }
    free(wf);
    free(wt);
    return rc;
}

int32_t pion_fs_std_rename(const char *from, int32_t flen, const char *to, int32_t tlen,
                           char *err_buf, int32_t err_cap) {
    return rename_impl(from, flen, to, tlen, 1, err_buf, err_cap);
}

int32_t pion_fs_std_rename_noreplace(const char *from, int32_t flen, const char *to, int32_t tlen,
                                     char *err_buf, int32_t err_cap) {
    return rename_impl(from, flen, to, tlen, 0, err_buf, err_cap);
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
 * becomes `\`; kind 1/2 selects file/directory. In auto mode (0), make
 * a directory link when the target — resolved against the
 * link's directory if relative — is an existing directory, else a file link;
 * unprivileged creation (Developer Mode) is requested and retried without
 * the flag on systems that reject it. */
int32_t pion_fs_std_symlink(const char *target, int32_t tlen, const char *link, int32_t llen, int32_t kind,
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
    DWORD flags = kind == 2 ? SYMBOLIC_LINK_FLAG_DIRECTORY : 0;
    if (kind == 0) {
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
        if (probe) {
            probe = long_path(probe);
            DWORD a = GetFileAttributesW(probe);
            if (a != INVALID_FILE_ATTRIBUTES && (a & FILE_ATTRIBUTE_DIRECTORY)) flags |= SYMBOLIC_LINK_FLAG_DIRECTORY;
            free(probe);
        }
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

/* ---- permissions, links, atomic writes, tree copy ----------------------- */

/* POSIX mode -> Windows read-only attribute (from owner write bit `0o200`)
 * and, when no group/other bits are set (`(mode & 0o077) == 0`), a protected
 * owner-only SD (`O:<UserSid>D:P(A;;GA;;;<UserSid>)(A;;GA;;;SY)` for files, with
 * `OICI` for directories). Follows a final link, as chmod(2) does. */
int32_t pion_fs_std_chmod(const char *path, int32_t len, int32_t mode, char *err_buf, int32_t err_cap) {
    WCHAR *wp = wpath(path, len, err_buf, err_cap);
    if (!wp) return -1;
    if (mode < 0 || mode > 07777) {
        free(wp);
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, "mode must be within 0..0o7777");
        return -1;
    }
    int want_private = (mode & 077) == 0;
    int has_write_owner = want_private;
    DWORD access = FILE_READ_ATTRIBUTES | FILE_WRITE_ATTRIBUTES |
                   (want_private ? (READ_CONTROL | WRITE_DAC | WRITE_OWNER) : 0);
    HANDLE h = CreateFileW(wp, access,
                           FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL, OPEN_EXISTING,
                           FILE_FLAG_BACKUP_SEMANTICS, NULL);
    if (h == INVALID_HANDLE_VALUE && want_private && GetLastError() == ERROR_ACCESS_DENIED) {
        has_write_owner = 0;
        access = FILE_READ_ATTRIBUTES | FILE_WRITE_ATTRIBUTES | READ_CONTROL | WRITE_DAC;
        h = CreateFileW(wp, access,
                        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL, OPEN_EXISTING,
                        FILE_FLAG_BACKUP_SEMANTICS, NULL);
    }
    if (h == INVALID_HANDLE_VALUE) {
        DWORD e = GetLastError();
        set_win_err(err_buf, err_cap, "open failed", e);
        fix_below_file(err_buf, err_cap, wp, e);
        free(wp);
        return -1;
    }
    free(wp);
    FILE_BASIC_INFO bi;
    int32_t rc = 0;
    if (!GetFileInformationByHandleEx(h, FileBasicInfo, &bi, sizeof bi)) {
        set_win_err(err_buf, err_cap, "GetFileInformationByHandleEx failed", GetLastError());
        rc = -1;
    } else {
        DWORD a = bi.FileAttributes;
        if (want_private) {
            DWORD se = 0;
            if (!pion_win_sddl_apply_handle(h, (a & FILE_ATTRIBUTE_DIRECTORY) != 0, has_write_owner, &se)) {
                set_win_err(err_buf, err_cap, "set owner-only DACL failed", se);
                rc = -1;
            }
        }
        DWORD na = (mode & 0200) ? (a & ~(DWORD)FILE_ATTRIBUTE_READONLY) : (a | FILE_ATTRIBUTE_READONLY);
        if (rc == 0 && na != a) {
            if (na == 0) na = FILE_ATTRIBUTE_NORMAL;
            FILE_BASIC_INFO nb;
            memset(&nb, 0, sizeof nb); /* zero times: leave them unchanged */
            nb.FileAttributes = na;
            if (!SetFileInformationByHandle(h, FileBasicInfo, &nb, sizeof nb)) {
                set_win_err(err_buf, err_cap, "SetFileInformationByHandle failed", GetLastError());
                rc = -1;
            }
        }
    }
    CloseHandle(h);
    return rc;
}

/* ---- owner-only permissions -------------------------------------------- */

int32_t pion_fs_std_fcheck_owner_only(int64_t h, char *err_buf, int32_t err_cap) {
    if (h < 0) {
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, "file_check_owner_only: file is closed");
        return -1;
    }
    int ok = 0;
    char why[256];
    DWORD e = 0;
    if (!pion_win_sddl_check_handle(to_handle(h), &ok, why, sizeof(why), &e)) {
        set_win_err(err_buf, err_cap, "check_owner_only failed", e);
        return -1;
    }
    if (!ok) {
        set_err(err_buf, err_cap, PION_IOERR_PERMISSION_DENIED, why);
        return -1;
    }
    return 0;
}

int32_t pion_fs_std_check_owner_only(const char *path, int32_t len, char *err_buf, int32_t err_cap) {
    WCHAR *wp = wpath(path, len, err_buf, err_cap);
    if (!wp) return -1;
    HANDLE h = CreateFileW(wp, READ_CONTROL | FILE_READ_ATTRIBUTES,
                           FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                           NULL, OPEN_EXISTING,
                           FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT, NULL);
    if (h == INVALID_HANDLE_VALUE) {
        DWORD e = GetLastError();
        set_win_err(err_buf, err_cap, "check_owner_only open failed", e);
        fix_below_file(err_buf, err_cap, wp, e);
        free(wp);
        return -1;
    }
    free(wp);
    FILE_ATTRIBUTE_TAG_INFO ti;
    if (!GetFileInformationByHandleEx(h, FileAttributeTagInfo, &ti, sizeof ti)) {
        DWORD e = GetLastError();
        CloseHandle(h);
        set_win_err(err_buf, err_cap, "check_owner_only attributes failed", e);
        return -1;
    }
    if (ti.FileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) {
        CloseHandle(h);
        set_err(err_buf, err_cap, PION_IOERR_FILESYSTEM_LOOP, "check_owner_only refused a reparse point");
        return -1;
    }
    int32_t rc = pion_fs_std_fcheck_owner_only((int64_t)(uintptr_t)h & INT64_MAX, err_buf, err_cap);
    CloseHandle(h);
    return rc;
}

/* REPARSE_DATA_BUFFER (ntifs.h, absent from user-mode headers). */
#define FS_REPARSE_MAX 16384
#define FS_SYMLINK_FLAG_RELATIVE 1
#ifndef FSCTL_GET_REPARSE_POINT
#define FSCTL_GET_REPARSE_POINT 0x000900A8
#endif
#ifndef FSCTL_SET_REPARSE_POINT
#define FSCTL_SET_REPARSE_POINT 0x000900A4
#endif
#ifndef ERROR_NOT_A_REPARSE_POINT
#define ERROR_NOT_A_REPARSE_POINT 4390
#endif
typedef struct {
    DWORD ReparseTag;
    WORD ReparseDataLength;
    WORD Reserved;
    WORD SubstituteNameOffset;
    WORD SubstituteNameLength;
    WORD PrintNameOffset;
    WORD PrintNameLength;
    /* Symlinks: DWORD Flags, then the path buffer; mount points: the buffer. */
} FsReparseHead;

/* Reads the reparse data of the open handle into `buf` (FS_REPARSE_MAX
 * bytes): 1 ok (`*got` bytes), 0 failure with `*err`. */
static int read_reparse(HANDLE h, BYTE *buf, DWORD *got, DWORD *err) {
    if (!DeviceIoControl(h, FSCTL_GET_REPARSE_POINT, NULL, 0, buf, FS_REPARSE_MAX, got, NULL)) {
        *err = GetLastError();
        return 0;
    }
    if (*got < sizeof(FsReparseHead)) {
        *err = ERROR_NOT_A_REPARSE_POINT;
        return 0;
    }
    return 1;
}

/* The target a symlink or junction's reparse data names, as Go's
 * `os.Readlink` gives it (malloc'd UTF-8): a relative symlink as stored, an
 * absolute one or a junction with the NT `\??\` prefix removed (`\??\UNC\x`
 * becomes `\\x`). NULL with `*err` for other reparse tags / bad data. */
static char *reparse_target(const BYTE *buf, DWORD got, DWORD *err) {
    const FsReparseHead *rh = (const FsReparseHead *)buf;
    size_t off;
    int relative = 0;
    if (rh->ReparseTag == IO_REPARSE_TAG_SYMLINK) {
        off = sizeof(FsReparseHead) + sizeof(DWORD);
        DWORD flags = 0;
        memcpy(&flags, buf + sizeof(FsReparseHead), sizeof flags);
        relative = (flags & FS_SYMLINK_FLAG_RELATIVE) != 0;
    } else if (rh->ReparseTag == IO_REPARSE_TAG_MOUNT_POINT) {
        off = sizeof(FsReparseHead);
    } else {
        *err = ERROR_NOT_A_REPARSE_POINT;
        return NULL;
    }
    size_t so = off + rh->SubstituteNameOffset, sl = rh->SubstituteNameLength;
    if (so + sl > got || (sl % sizeof(WCHAR)) != 0) {
        *err = ERROR_INVALID_DATA;
        return NULL;
    }
    size_t n = sl / sizeof(WCHAR);
    WCHAR *w = (WCHAR *)malloc((n + 3) * sizeof(WCHAR));
    if (!w) {
        *err = ERROR_NOT_ENOUGH_MEMORY;
        return NULL;
    }
    memcpy(w, buf + so, sl);
    w[n] = L'\0';
    WCHAR *p = w;
    if (!relative && n >= 4 && wcsncmp(w, L"\\??\\", 4) == 0) {
        p = w + 4;
        if (wcsncmp(p, L"UNC\\", 4) == 0) {
            p += 2; /* "UNC\x" -> "\\x" in place */
            p[0] = L'\\';
            p[1] = L'\\';
        }
    }
    char *out = wide_to_utf8(p);
    free(w);
    if (!out) *err = ERROR_NOT_ENOUGH_MEMORY;
    return out;
}

/* Opens the entry itself (a link is not followed), for reading attributes. */
static HANDLE open_link_entry(const WCHAR *wp, DWORD share) {
    return CreateFileW(wp, FILE_READ_ATTRIBUTES, share, NULL, OPEN_EXISTING,
                       FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT, NULL);
}

char *pion_fs_std_readlink(const char *path, int32_t len, char *err_buf, int32_t err_cap) {
    WCHAR *wp = wpath(path, len, err_buf, err_cap);
    if (!wp) return NULL;
    HANDLE h = open_link_entry(wp, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE);
    if (h == INVALID_HANDLE_VALUE) {
        DWORD e = GetLastError();
        set_win_err(err_buf, err_cap, "readlink failed", e);
        fix_below_file(err_buf, err_cap, wp, e);
        free(wp);
        return NULL;
    }
    free(wp);
    BYTE *buf = (BYTE *)malloc(FS_REPARSE_MAX);
    char *out = NULL;
    DWORD got = 0, e = 0;
    if (!buf) {
        set_err(err_buf, err_cap, PION_IOERR_OUT_OF_MEMORY, "readlink: out of memory");
    } else if (!read_reparse(h, buf, &got, &e) || !(out = reparse_target(buf, got, &e))) {
        set_win_err(err_buf, err_cap, "readlink failed", e);
        /* Not a symlink / junction: POSIX readlink says EINVAL. */
        if (e == ERROR_NOT_A_REPARSE_POINT || e == ERROR_INVALID_FUNCTION) {
            pion_ioerr_tag(err_buf, err_cap, PION_IOERR_INVALID_INPUT, (int64_t)e);
        }
    }
    free(buf);
    CloseHandle(h);
    return out;
}

/* FILE_RENAME_INFO with the Windows 10 1607+ `Flags` member (MinGW-w64
 * headers may only have the BOOLEAN `ReplaceIfExists`); same layout. */
#define FS_FILE_RENAME_INFO_EX_CLASS 22
#define FS_RENAME_REPLACE_IF_EXISTS 0x1
#define FS_RENAME_POSIX_SEMANTICS 0x2
#define FS_RENAME_IGNORE_READONLY 0x40
typedef struct {
    DWORD Flags;
    HANDLE RootDirectory;
    DWORD FileNameLength;
    WCHAR FileName[1];
} FsRenameInfoEx;

/* Renames the open handle `h` to `wto` replacing an existing file: POSIX
 * semantics (works while others hold the target open with delete sharing)
 * and ignoring a read-only target. 1 ok, 0 failure (`*err`).
 * On access denial, include the last observed status in the caller's context. */
static int rename_handle(HANDLE h, const WCHAR *wto, int replace, DWORD *err, char what[FS_DENIED_CTX_CAP]) {
    size_t n = wcslen(wto);
    size_t sz = sizeof(FsRenameInfoEx) + n * sizeof(WCHAR);
    FsRenameInfoEx *ri = (FsRenameInfoEx *)calloc(1, sz);
    if (!ri) {
        *err = ERROR_NOT_ENOUGH_MEMORY;
        return 0;
    }
    /* POSIX_SEMANTICS and IGNORE_READONLY only qualify replacing a target:
     * without REPLACE_IF_EXISTS (rename_noreplace) no flag is set. */
    ri->Flags = replace ? (FS_RENAME_REPLACE_IF_EXISTS | FS_RENAME_POSIX_SEMANTICS | FS_RENAME_IGNORE_READONLY) : 0;
    ri->RootDirectory = NULL;
    ri->FileNameLength = (DWORD)(n * sizeof(WCHAR));
    memcpy(ri->FileName, wto, (n + 1) * sizeof(WCHAR));
    FsRtlGetLastNtStatusFn get_ntstatus = resolve_rtl_last_ntstatus();
    BOOL ok = FALSE;
    for (int attempt = 0;; attempt++) {
        ok = SetFileInformationByHandle(h, (FILE_INFO_BY_HANDLE_CLASS)FS_FILE_RENAME_INFO_EX_CLASS, ri, (DWORD)sz);
        if (ok) break;
        DWORD e = GetLastError();
        if (e == ERROR_ACCESS_DENIED && retry_denied(get_ntstatus, replace, attempt, "rename failed", what)) continue;
        *err = e;
        break;
    }
    free(ri);
    return ok ? 1 : 0;
}

/* Directory part (malloc'd UTF-8, "." when none) and last component of a
 * UTF-8 path, splitting on `\` and `/`. */
static char *split_dir_u8(const char *path, const char **base) {
    const char *slash = NULL;
    for (const char *q = path; *q; q++) {
        if (*q == '\\' || *q == '/') slash = q;
    }
    if (!slash) {
        /* `C:name` is relative to drive C's directory. */
        if (((path[0] >= 'A' && path[0] <= 'Z') || (path[0] >= 'a' && path[0] <= 'z')) && path[1] == ':') {
            *base = path + 2;
            char *d = (char *)malloc(3);
            if (d) {
                d[0] = path[0];
                d[1] = ':';
                d[2] = '\0';
            }
            return d;
        }
        *base = path;
        char *d = (char *)malloc(2);
        if (d) {
            d[0] = '.';
            d[1] = '\0';
        }
        return d;
    }
    *base = slash + 1;
    size_t n = (size_t)(slash - path) + 1; /* keep the separator: `C:\`, `\` */
    char *d = (char *)malloc(n + 1);
    if (!d) return NULL;
    memcpy(d, path, n);
    d[n] = '\0';
    return d;
}

/* Atomic replace (see the POSIX twin for the three steps). Windows:
 * `atomic_create` makes the `CREATE_NEW` temporary beside the target
 * (`GENERIC_READ | GENERIC_WRITE | DELETE`, shared for reading and deleting only) and remembers whether
 * an existing regular-file target is read-only; `atomic_commit` flushes it
 * (`FlushFileBuffers`), carries the read-only attribute over and renames the
 * open handle over the target (`FileRenameInfoEx` with POSIX semantics and
 * `IGNORE_READONLY_ATTRIBUTE`, so a read-only target or one others hold open
 * with delete sharing is still replaced); systems without it (before
 * Windows 10 1607, FAT) close the handle and use
 * `MoveFileExW(REPLACE_EXISTING | WRITE_THROUGH)`. NTFS journals the rename
 * itself; there is no directory flush. `atomic_abort` deletes the temporary
 * through its handle. `*dir_out` is always -1. */
char *pion_fs_std_atomic_create(const char *path, int32_t len, const char *tname, int32_t tlen,
                                int64_t *fd_out, int64_t *dir_out, int64_t *mode_out,
                                char *err_buf, int32_t err_cap) {
    *fd_out = -1;
    if (!tname || tlen <= 0 || strlen(tname) != (size_t)tlen) {
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, "temporary name must be non-empty and NUL-free");
        return NULL;
    }
    WCHAR *wp = wpath(path, len, err_buf, err_cap);
    if (!wp) return NULL;
    const char *base = NULL;
    char *dir = split_dir_u8(path, &base);
    if (!dir) {
        free(wp);
        set_err(err_buf, err_cap, PION_IOERR_OUT_OF_MEMORY, "out of memory");
        return NULL;
    }
    if (base[0] == '\0' || strcmp(base, ".") == 0 || strcmp(base, "..") == 0) {
        free(wp);
        free(dir);
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, "path must name a file");
        return NULL;
    }
    DWORD ta = GetFileAttributesW(wp);
    free(wp);
    if (ta != INVALID_FILE_ATTRIBUTES && (ta & FILE_ATTRIBUTE_DIRECTORY) && !(ta & FILE_ATTRIBUTE_REPARSE_POINT)) {
        free(dir);
        set_err(err_buf, err_cap, PION_IOERR_IS_A_DIRECTORY, "target is a directory");
        return NULL;
    }
    int ro = ta != INVALID_FILE_ATTRIBUTES && !(ta & FILE_ATTRIBUTE_REPARSE_POINT) && (ta & FILE_ATTRIBUTE_READONLY);
    size_t dl = strlen(dir);
    char *tmp8 = (char *)malloc(dl + (size_t)tlen + 2);
    if (!tmp8) {
        free(dir);
        set_err(err_buf, err_cap, PION_IOERR_OUT_OF_MEMORY, "out of memory");
        return NULL;
    }
    int sep = !(dl == 1 && dir[0] == '.') && dl > 0 && dir[dl - 1] != '\\' && dir[dl - 1] != '/' && !(dl == 2 && dir[1] == ':');
    const char *prefix = (dl == 1 && dir[0] == '.') ? "" : dir;
    snprintf(tmp8, dl + (size_t)tlen + 2, "%s%s%s", prefix, sep ? "\\" : "", tname);
    HANDLE h = INVALID_HANDLE_VALUE;
    DWORD e = 0;
    WCHAR *wtmp = utf8_to_wide(tmp8);
    if (!wtmp) {
        e = ERROR_NO_UNICODE_TRANSLATION;
    } else {
        wtmp = long_path(wtmp);
        /* Share read and delete: once committed this handle is the target until
         * it is closed, and other writers must be able to rename over it and
         * readers to open it (as on POSIX); nobody else may write it. */
        h = CreateFileW(wtmp, GENERIC_READ | GENERIC_WRITE | DELETE, FILE_SHARE_READ | FILE_SHARE_DELETE, NULL,
                        CREATE_NEW, FILE_ATTRIBUTE_NORMAL, NULL);
        if (h == INVALID_HANDLE_VALUE) e = GetLastError();
    }
    free(dir);
    if (h == INVALID_HANDLE_VALUE) {
        set_win_err(err_buf, err_cap, "create temporary failed", e);
        if (wtmp) fix_below_file(err_buf, err_cap, wtmp, e);
        if (e == ERROR_FILE_EXISTS || e == ERROR_ALREADY_EXISTS) *fd_out = -2; /* pick another name */
        free(wtmp);
        free(tmp8);
        return NULL;
    }
    free(wtmp);
    *fd_out = (int64_t)(uintptr_t)h & INT64_MAX;
    *dir_out = -1;
    *mode_out = ro ? 1 : -1;
    return tmp8;
}

int32_t pion_fs_std_atomic_abort(int64_t fd, int64_t dirfd, const char *tmp, int32_t tlen,
                                 char *err_buf, int32_t err_cap) {
    (void)dirfd;
    if (fd >= 0) {
        DWORD de = 0;
        int ok = delete_handle(to_handle(fd), &de);
        CloseHandle(to_handle(fd));
        if (ok) return 0;
    }
    WCHAR *wt = wpath(tmp, tlen, err_buf, err_cap);
    if (!wt) return -1;
    int32_t rc = 0;
    /* The commit may already have made it read-only. */
    (void)SetFileAttributesW(wt, FILE_ATTRIBUTE_NORMAL);
    if (!DeleteFileW(wt)) {
        DWORD e = GetLastError();
        if (!is_not_found(e)) {
            set_win_err(err_buf, err_cap, "remove temporary failed", e);
            rc = -1;
        }
    }
    free(wt);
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
    char scratch[PION_IOERR_RECORD_CAP];
    if (fd < 0) {
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, "the temporary file was closed before commit");
        abort_noting(-1, dirfd, tmp, tlen, err_buf, err_cap);
        return -1;
    }
    HANDLE h = to_handle(fd);
    WCHAR *wp = wpath(path, plen, err_buf, err_cap);
    if (!wp) {
        abort_noting(fd, dirfd, tmp, tlen, err_buf, err_cap);
        return -1;
    }
    wp = long_path_ex(wp, 1);
    int ok = 1;
    if (!FlushFileBuffers(h)) {
        set_win_err(err_buf, err_cap, "FlushFileBuffers failed", GetLastError());
        ok = 0;
    }
    if (ok && keep_mode >= 0) {
        FILE_BASIC_INFO nb;
        memset(&nb, 0, sizeof nb);
        nb.FileAttributes = FILE_ATTRIBUTE_READONLY;
        if (!SetFileInformationByHandle(h, FileBasicInfo, &nb, sizeof nb)) {
            set_win_err(err_buf, err_cap, "set read-only failed", GetLastError());
            ok = 0;
        }
    }
    int closed = 0;
    if (ok) {
        DWORD re = 0;
        char what[FS_DENIED_CTX_CAP] = "rename failed";
        if (!rename_handle(h, wp, 1, &re, what)) {
            if (re == ERROR_INVALID_PARAMETER || re == ERROR_NOT_SUPPORTED || re == ERROR_INVALID_FUNCTION) {
                /* No FileRenameInfoEx: close and move by name. */
                CloseHandle(h);
                closed = 1;
                WCHAR *wt = wpath(tmp, tlen, scratch, (int32_t)sizeof scratch);
                re = 0;
                if (!wt) re = ERROR_NOT_ENOUGH_MEMORY;
                else if (!MoveFileExW(wt, wp, MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH)) re = GetLastError();
                free(wt);
            }
            if (re != 0) {
                set_win_err(err_buf, err_cap, what, re);
                if (wpath_is_dir(wp)) pion_ioerr_tag(err_buf, err_cap, PION_IOERR_IS_A_DIRECTORY, (int64_t)re);
                ok = 0;
            }
        }
    }
    free(wp);
    if (!ok) {
        if (!closed && keep_mode >= 0) {
            FILE_BASIC_INFO nb;
            memset(&nb, 0, sizeof nb);
            nb.FileAttributes = FILE_ATTRIBUTE_NORMAL;
            (void)SetFileInformationByHandle(h, FileBasicInfo, &nb, sizeof nb);
        }
        abort_noting(closed ? -1 : fd, dirfd, tmp, tlen, err_buf, err_cap);
        return -1;
    }
    if (!closed) CloseHandle(h);
    return 0;
}

/* Copies regular file `src` (a link is not followed: InvalidInput; a
 * directory IsADirectory) into the open handle `out`. Bytes copied, or -1;
 * `*mode_out` 1 when the source is read-only, else -1. */
int64_t pion_fs_std_copy_into(const char *src, int32_t slen, int64_t out, int64_t *mode_out,
                              char *err_buf, int32_t err_cap) {
    WCHAR *ws = wpath(src, slen, err_buf, err_cap);
    if (!ws) return -1;
    if (out < 0) {
        free(ws);
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, "copy: destination is closed");
        return -1;
    }
    HANDLE in = CreateFileW(ws, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL,
                            OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT, NULL);
    if (in == INVALID_HANDLE_VALUE) {
        DWORD e = GetLastError();
        set_win_err(err_buf, err_cap, "copy: open source failed", e);
        fix_below_file(err_buf, err_cap, ws, e);
        free(ws);
        return -1;
    }
    free(ws);
    FILE_ATTRIBUTE_TAG_INFO ti;
    memset(&ti, 0, sizeof ti);
    if (!GetFileInformationByHandleEx(in, FileAttributeTagInfo, &ti, sizeof ti) ||
        (ti.FileAttributes & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT)) || GetFileType(in) != FILE_TYPE_DISK) {
        set_err(err_buf, err_cap, (ti.FileAttributes & FILE_ATTRIBUTE_DIRECTORY) && !(ti.FileAttributes & FILE_ATTRIBUTE_REPARSE_POINT)
                                      ? PION_IOERR_IS_A_DIRECTORY : PION_IOERR_INVALID_INPUT,
                "copy: source is not a regular file");
        CloseHandle(in);
        return -1;
    }
    *mode_out = (ti.FileAttributes & FILE_ATTRIBUTE_READONLY) ? 1 : -1;
    char *buf = (char *)malloc(256 * 1024);
    if (!buf) {
        CloseHandle(in);
        set_err(err_buf, err_cap, PION_IOERR_OUT_OF_MEMORY, "copy: out of memory");
        return -1;
    }
    int64_t total = 0;
    for (;;) {
        DWORD got = 0;
        if (!ReadFile(in, buf, 256 * 1024, &got, NULL)) {
            DWORD e = GetLastError();
            if (e == ERROR_HANDLE_EOF) break;
            set_win_err(err_buf, err_cap, "copy: ReadFile failed", e);
            total = -1;
            break;
        }
        if (got == 0) break;
        DWORD off = 0;
        while (off < got) {
            DWORD put = 0;
            if (!WriteFile(to_handle(out), buf + off, got - off, &put, NULL) || put == 0) {
                set_win_err(err_buf, err_cap, "copy: WriteFile failed", GetLastError());
                total = -1;
                break;
            }
            off += put;
        }
        if (total < 0) break;
        total += (int64_t)got;
    }
    free(buf);
    CloseHandle(in);
    return total;
}

/* ---- copy_all ----------------------------------------------------------- */

typedef struct {
    DWORD dst_vol; /* the destination root directory, never copied into itself */
    DWORD dst_hi;
    DWORD dst_lo;
    int have_dst;
} WCopyCtx;

typedef struct {
    WCHAR *w;
    char *u8;
} WNameEnt;

static int wname_cmp(const void *a, const void *b) {
    return strcmp(((const WNameEnt *)a)->u8, ((const WNameEnt *)b)->u8);
}

static int handle_id(HANDLE h, DWORD *vol, DWORD *hi, DWORD *lo) {
    BY_HANDLE_FILE_INFORMATION bi;
    if (!GetFileInformationByHandle(h, &bi)) return 0;
    *vol = bi.dwVolumeSerialNumber;
    *hi = bi.nFileIndexHigh;
    *lo = bi.nFileIndexLow;
    return 1;
}

static int wcopy_entry(const WCHAR *ws, const WCHAR *wd, int depth, WCopyCtx *cx, char *err_buf, int32_t err_cap);

/* Creates the symlink `wd` with the target of the link open at `h`; a
 * directory link when the source link is one. */
static int wcopy_symlink(HANDLE h, const WCHAR *ws, const WCHAR *wd, DWORD attrs, char *err_buf, int32_t err_cap) {
    BYTE *buf = (BYTE *)malloc(FS_REPARSE_MAX);
    if (!buf) {
        set_err(err_buf, err_cap, PION_IOERR_OUT_OF_MEMORY, "out of memory");
        return -1;
    }
    DWORD got = 0, e = 0;
    char *t8 = NULL;
    if (!read_reparse(h, buf, &got, &e) || !(t8 = reparse_target(buf, got, &e))) {
        free(buf);
        set_win_err_at(err_buf, err_cap, "read link failed", ws, e);
        return -1;
    }
    free(buf);
    WCHAR *wt = utf8_to_wide(t8);
    free(t8);
    if (!wt) {
        set_err(err_buf, err_cap, PION_IOERR_OUT_OF_MEMORY, "out of memory");
        return -1;
    }
    DWORD flags = (attrs & FILE_ATTRIBUTE_DIRECTORY) ? SYMBOLIC_LINK_FLAG_DIRECTORY : 0;
    BOOLEAN ok = CreateSymbolicLinkW(wd, wt, flags | SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE);
    e = ok ? 0 : GetLastError();
    if (!ok && e == ERROR_INVALID_PARAMETER) {
        ok = CreateSymbolicLinkW(wd, wt, flags);
        e = ok ? 0 : GetLastError();
    }
    free(wt);
    if (!ok) {
        set_win_err_at(err_buf, err_cap, "CreateSymbolicLinkW failed", wd, e);
        fix_below_file(err_buf, err_cap, wd, e);
        if (e == ERROR_ACCESS_DENIED && GetFileAttributesW(wd) != INVALID_FILE_ATTRIBUTES) {
            pion_ioerr_tag(err_buf, err_cap, PION_IOERR_ALREADY_EXISTS, (int64_t)e);
        }
        return -1;
    }
    return 0;
}

/* Recreates the junction open at `h` as a new junction `wd`: an empty
 * directory given the same reparse data (no privilege needed). */
static int wcopy_junction(HANDLE h, const WCHAR *ws, const WCHAR *wd, char *err_buf, int32_t err_cap) {
    BYTE *buf = (BYTE *)malloc(FS_REPARSE_MAX);
    if (!buf) {
        set_err(err_buf, err_cap, PION_IOERR_OUT_OF_MEMORY, "out of memory");
        return -1;
    }
    DWORD got = 0, e = 0;
    if (!read_reparse(h, buf, &got, &e)) {
        free(buf);
        set_win_err_at(err_buf, err_cap, "read junction failed", ws, e);
        return -1;
    }
    if (!CreateDirectoryW(wd, NULL)) {
        e = GetLastError();
        free(buf);
        set_win_err_at(err_buf, err_cap, "CreateDirectoryW failed", wd, e);
        fix_below_file(err_buf, err_cap, wd, e);
        return -1;
    }
    HANDLE dh = CreateFileW(wd, GENERIC_WRITE | DELETE, 0, NULL, OPEN_EXISTING,
                            FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT, NULL);
    DWORD put = 0;
    int ok = dh != INVALID_HANDLE_VALUE &&
             DeviceIoControl(dh, FSCTL_SET_REPARSE_POINT, buf, got, NULL, 0, &put, NULL);
    e = ok ? 0 : GetLastError();
    free(buf);
    if (!ok) {
        set_win_err_at(err_buf, err_cap, "set junction failed", wd, e);
        if (dh != INVALID_HANDLE_VALUE) {
            DWORD de = 0;
            (void)delete_handle(dh, &de);
            CloseHandle(dh);
        } else {
            (void)RemoveDirectoryW(wd);
        }
        return -1;
    }
    CloseHandle(dh);
    return 0;
}

/* Copies the real directory open at `h` (`ws`) into `wd`. The source handle
 * is held without FILE_SHARE_DELETE, so the directory cannot be renamed or
 * swapped for a link while its entries are copied. */
static int wcopy_dir(HANDLE h, const WCHAR *ws, const WCHAR *wd, DWORD attrs, int depth, WCopyCtx *cx,
                     char *err_buf, int32_t err_cap) {
    DWORD vol, hi, lo;
    if (cx->have_dst && handle_id(h, &vol, &hi, &lo) && vol == cx->dst_vol && hi == cx->dst_hi && lo == cx->dst_lo) {
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, "the destination is inside the source");
        return -1;
    }
    if (depth > 4096) {
        set_win_err_at(err_buf, err_cap, "directory tree deeper than 4096 levels", ws, ERROR_CANT_RESOLVE_FILENAME);
        return -1;
    }
    int created = CreateDirectoryW(wd, NULL) ? 1 : 0;
    if (!created) {
        DWORD e = GetLastError();
        DWORD da = GetFileAttributesW(wd);
        if (e != ERROR_ALREADY_EXISTS || da == INVALID_FILE_ATTRIBUTES) {
            set_win_err_at(err_buf, err_cap, "CreateDirectoryW failed", wd, e);
            fix_below_file(err_buf, err_cap, wd, e);
            return -1;
        }
        /* A link or junction at the destination, the top included, is never
         * followed (as on POSIX). */
        if (!(da & FILE_ATTRIBUTE_DIRECTORY) || (da & FILE_ATTRIBUTE_REPARSE_POINT)) {
            /* A file, or a link / junction we refuse to follow. */
            set_win_err_at(err_buf, err_cap, "destination is not a directory", wd, e);
            pion_ioerr_tag(err_buf, err_cap, PION_IOERR_NOT_A_DIRECTORY, (int64_t)e);
            return -1;
        }
    }
    if (!cx->have_dst) {
        HANDLE dh = CreateFileW(wd, FILE_READ_ATTRIBUTES, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL,
                                OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, NULL);
        if (dh != INVALID_HANDLE_VALUE) {
            DWORD sv, sh, sl;
            cx->have_dst = handle_id(dh, &cx->dst_vol, &cx->dst_hi, &cx->dst_lo);
            CloseHandle(dh);
            if (cx->have_dst && handle_id(h, &sv, &sh, &sl) && sv == cx->dst_vol && sh == cx->dst_hi && sl == cx->dst_lo) {
                set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, "source and destination are the same directory");
                return -1;
            }
        }
    }
    WCHAR *pat = join_star(ws);
    if (!pat) {
        set_err(err_buf, err_cap, PION_IOERR_OUT_OF_MEMORY, "out of memory");
        return -1;
    }
    /* All names first, then copied in byte-wise UTF-8 order (as `read_dir`
     * and POSIX `copy_all`), so what is already copied when an entry fails
     * is the same on every platform. */
    WIN32_FIND_DATAW fd;
    HANDLE fh = FindFirstFileExW(pat, FindExInfoBasic, &fd, FindExSearchNameMatch, NULL, 0);
    free(pat);
    int rc = 0;
    size_t n = 0, cap = 16;
    WNameEnt *ents = NULL;
    if (fh == INVALID_HANDLE_VALUE) {
        DWORD e = GetLastError();
        if (e != ERROR_FILE_NOT_FOUND) {
            set_win_err_at(err_buf, err_cap, "FindFirstFileExW failed", ws, e);
            rc = -1;
        }
    } else {
        ents = (WNameEnt *)malloc(cap * sizeof(WNameEnt));
        if (!ents) rc = -2;
        do {
            if (rc != 0) break;
            if (is_dot(fd.cFileName)) continue;
            if (n == cap) {
                WNameEnt *ne = (WNameEnt *)realloc(ents, cap * 2 * sizeof(WNameEnt));
                if (!ne) {
                    rc = -2;
                    break;
                }
                ents = ne;
                cap *= 2;
            }
            ents[n].w = _wcsdup(fd.cFileName);
            ents[n].u8 = ents[n].w ? wide_to_utf8(fd.cFileName) : NULL;
            if (!ents[n].u8) {
                free(ents[n].w);
                rc = -2;
                break;
            }
            n++;
        } while (FindNextFileW(fh, &fd));
        if (rc == 0) {
            DWORD e = GetLastError();
            if (e != ERROR_NO_MORE_FILES) {
                set_win_err_at(err_buf, err_cap, "FindNextFileW failed", ws, e);
                rc = -1;
            }
        }
        FindClose(fh);
        if (rc == -2) {
            set_err(err_buf, err_cap, PION_IOERR_OUT_OF_MEMORY, "out of memory");
            rc = -1;
        }
        if (rc == 0) qsort(ents, n, sizeof(WNameEnt), wname_cmp);
        for (size_t i = 0; i < n; i++) {
            if (rc == 0) {
                WCHAR *cs = join_child(ws, ents[i].w);
                WCHAR *cd = join_child(wd, ents[i].w);
                if (!cs || !cd) {
                    set_err(err_buf, err_cap, PION_IOERR_OUT_OF_MEMORY, "out of memory");
                    rc = -1;
                } else {
                    rc = wcopy_entry(cs, cd, depth + 1, cx, err_buf, err_cap);
                }
                free(cs);
                free(cd);
            }
            free(ents[i].w);
            free(ents[i].u8);
        }
        free(ents);
    }
    if (rc == 0 && created && (attrs & FILE_ATTRIBUTE_READONLY)) {
        (void)SetFileAttributesW(wd, FILE_ATTRIBUTE_READONLY);
    }
    return rc;
}

/* Copies the entry `ws` (never following it) to `wd`. */
static int wcopy_entry(const WCHAR *ws, const WCHAR *wd, int depth, WCopyCtx *cx, char *err_buf, int32_t err_cap) {
    /* No FILE_SHARE_DELETE: the entry cannot be renamed or replaced while held. */
    HANDLE h = open_link_entry(ws, FILE_SHARE_READ | FILE_SHARE_WRITE);
    if (h == INVALID_HANDLE_VALUE) {
        DWORD e = GetLastError();
        if (depth > 0 && is_not_found(e)) return 0; /* vanished meanwhile */
        set_win_err_at(err_buf, err_cap, "open failed", ws, e);
        if (depth == 0) fix_below_file(err_buf, err_cap, ws, e);
        return -1;
    }
    FILE_ATTRIBUTE_TAG_INFO ti;
    if (!GetFileInformationByHandleEx(h, FileAttributeTagInfo, &ti, sizeof ti)) {
        DWORD e = GetLastError();
        CloseHandle(h);
        set_win_err_at(err_buf, err_cap, "GetFileInformationByHandleEx failed", ws, e);
        return -1;
    }
    int rc;
    DWORD a = ti.FileAttributes;
    if ((a & FILE_ATTRIBUTE_REPARSE_POINT) && ti.ReparseTag == IO_REPARSE_TAG_SYMLINK) {
        rc = wcopy_symlink(h, ws, wd, a, err_buf, err_cap);
    } else if ((a & FILE_ATTRIBUTE_REPARSE_POINT) && ti.ReparseTag == IO_REPARSE_TAG_MOUNT_POINT) {
        rc = wcopy_junction(h, ws, wd, err_buf, err_cap);
    } else if (a & FILE_ATTRIBUTE_DIRECTORY) {
        rc = wcopy_dir(h, ws, wd, a, depth, cx, err_buf, err_cap);
    } else if (GetFileType(h) != FILE_TYPE_DISK || (a & FILE_ATTRIBUTE_DEVICE)) {
        set_win_err_at(err_buf, err_cap, "not a regular file, directory or symbolic link", ws, ERROR_INVALID_PARAMETER);
        pion_ioerr_tag(err_buf, err_cap, PION_IOERR_INVALID_INPUT, ERROR_INVALID_PARAMETER);
        rc = -1;
    } else {
        /* CopyFileExW's FAIL_IF_EXISTS follows a symlink at the destination
         * name (a dangling one is written through): anything already there
         * is AlreadyExists, as POSIX O_EXCL | O_NOFOLLOW says. */
        if (GetFileAttributesW(wd) != INVALID_FILE_ATTRIBUTES) {
            set_win_err_at(err_buf, err_cap, "destination exists", wd, ERROR_FILE_EXISTS);
            CloseHandle(h);
            return -1;
        }
        /* COPY_FILE_COPY_SYMLINK: if the file was swapped for a link after
         * the check, the link is copied, never what it points at. */
        if (CopyFileExW(ws, wd, NULL, NULL, NULL, COPY_FILE_FAIL_IF_EXISTS | COPY_FILE_COPY_SYMLINK)) {
            rc = 0;
        } else {
            DWORD e = GetLastError();
            set_win_err_at(err_buf, err_cap, "CopyFileExW failed", wd, e);
            if (e == ERROR_FILE_EXISTS || e == ERROR_ALREADY_EXISTS ||
                (e == ERROR_ACCESS_DENIED && GetFileAttributesW(wd) != INVALID_FILE_ATTRIBUTES)) {
                pion_ioerr_tag(err_buf, err_cap, PION_IOERR_ALREADY_EXISTS, (int64_t)e);
            }
            fix_below_file(err_buf, err_cap, wd, e);
            rc = -1;
        }
    }
    CloseHandle(h);
    return rc;
}

int32_t pion_fs_std_copy_all(const char *src, int32_t slen, const char *dst, int32_t dlen,
                             char *err_buf, int32_t err_cap) {
    WCHAR *ws = wpath(src, slen, err_buf, err_cap);
    if (!ws) return -1;
    WCHAR *wd = wpath(dst, dlen, err_buf, err_cap);
    if (!wd) {
        free(ws);
        return -1;
    }
    /* Children are joined onto the roots: start from the `\\?\` forms. */
    ws = long_path_ex(ws, 1);
    wd = long_path_ex(wd, 1);
    WCopyCtx cx;
    memset(&cx, 0, sizeof cx);
    int32_t rc = wcopy_entry(ws, wd, 0, &cx, err_buf, err_cap);
    free(ws);
    free(wd);
    return rc;
}

/* Retain each ancestor without FILE_SHARE_DELETE. Use the resolved, extended
 * name of the initial handle so a relative path, cwd or prefix link cannot
 * redirect subsequent operations. Pion aliases share one close token. */
typedef struct pion_dir_win {
    LONG refcount;
    HANDLE h;
    struct pion_dir_win *parent;
    WCHAR *path;
} WinDir;

static WinDir *dir_ptr(int64_t h) {
    return (WinDir *)(uintptr_t)h;
}

static int verify_under(HANDLE child, HANDLE parent, char *err, int32_t cap) {
    WCHAR *p = final_path(parent);
    WCHAR *c = final_path(child);
    int ok = 0;
    if (p && c) {
        size_t n = wcslen(p);
        while (n && (p[n - 1] == L'\\' || p[n - 1] == L'/')) --n;
        ok = n && wcslen(c) > n + 1 &&
             CompareStringOrdinal(p, (int)n, c, (int)n, TRUE) == CSTR_EQUAL &&
             (c[n] == L'\\' || c[n] == L'/') && !wcspbrk(c + n + 1, L"/\\");
    }
    free(p);
    free(c);
    if (!ok) set_err(err, cap, PION_IOERR_INVALID_INPUT, "cannot verify directory membership");
    return ok;
}

static WCHAR *child_path(WinDir *d, const char *name, char *err, int32_t cap) {
    WCHAR *leaf = utf8_to_wide(name);
    if (!leaf) {
        set_err(err, cap, PION_IOERR_INVALID_INPUT, "invalid UTF-8 component");
        return NULL;
    }
    WCHAR *path = join_child(d->path, leaf);
    free(leaf);
    if (!path) set_err(err, cap, PION_IOERR_OUT_OF_MEMORY, "directory path allocation failed");
    return path;
}

int64_t pion_fs_dir_open(int64_t parent, const char *name, int32_t len, char *err, int32_t cap) {
    WinDir *p = parent < 0 ? NULL : dir_ptr(parent);
    WCHAR *wp = p ? child_path(p, name, err, cap) : wpath(name, len, err, cap);
    if (!wp) return -1;
    /* Attribute-only opens need not participate in share checks. */
    DWORD access = FILE_READ_ATTRIBUTES | FILE_LIST_DIRECTORY;
    DWORD share = FILE_SHARE_READ | FILE_SHARE_WRITE;
    DWORD attrs = FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT;
    HANDLE h = CreateFileW(wp, access, share, NULL, OPEN_EXISTING, attrs, NULL);
    if (h == INVALID_HANDLE_VALUE) {
        DWORD e = GetLastError();
        set_win_err(err, cap, "open directory failed", e);
        if (!p) fix_below_file(err, cap, wp, e);
        free(wp);
        return -1;
    }
    int ok = check_nofollow(&h, wp, FS_O_NOFOLLOW, access, OPEN_EXISTING, attrs, share, err, cap);
    free(wp);
    if (!ok || (p && !verify_under(h, p->h, err, cap))) goto fail;
    FILE_ATTRIBUTE_TAG_INFO ti;
    if (!GetFileInformationByHandleEx(h, FileAttributeTagInfo, &ti, sizeof ti)) {
        set_win_err(err, cap, "directory attributes failed", GetLastError());
        goto fail;
    }
    if (!(ti.FileAttributes & FILE_ATTRIBUTE_DIRECTORY)) {
        set_err(err, cap, PION_IOERR_NOT_A_DIRECTORY, "open_dir: not a directory");
        goto fail;
    }
    WinDir *d = malloc(sizeof *d);
    if (!d) {
        set_err(err, cap, PION_IOERR_OUT_OF_MEMORY, "directory allocation failed");
        goto fail;
    }
    d->path = final_path(h);
    if (!d->path) {
        set_win_err(err, cap, "directory name failed", GetLastError());
        free(d);
        goto fail;
    }
    d->h = h;
    d->refcount = 1;
    d->parent = p;
    if (p) InterlockedIncrement(&p->refcount);
    return (int64_t)(uintptr_t)d;
fail:
    CloseHandle(h);
    return -1;
}

int32_t pion_fs_dir_close(int64_t h, char *err, int32_t cap) {
    DWORD e = 0;
    WinDir *d = dir_ptr(h);
    while (d && InterlockedDecrement(&d->refcount) == 0) {
        WinDir *p = d->parent;
        if (!CloseHandle(d->h) && !e) e = GetLastError();
        free(d->path);
        free(d);
        d = p;
    }
    if (e) set_win_err(err, cap, "close directory failed", e);
    return e ? -1 : 0;
}

int64_t pion_fs_dir_file(int64_t h, const char *name, int32_t flags, int32_t mode, char *err, int32_t cap) {
    WinDir *d = dir_ptr(h);
    WCHAR *wp = child_path(d, name, err, cap);
    return wp ? open_wide(wp, d->h, flags, mode, err, cap) : -1;
}

/* Open the entry itself and keep it in place through the mutation. With
 * `missing`, a name that is not there sets it instead of the error. */
static HANDLE child_handle_try(WinDir *d, const char *name, DWORD access, int *missing, char *err, int32_t cap) {
    WCHAR *wp = child_path(d, name, err, cap);
    if (!wp) return INVALID_HANDLE_VALUE;
    HANDLE h = CreateFileW(wp, access | FILE_READ_ATTRIBUTES, FILE_SHARE_READ | FILE_SHARE_WRITE,
                           NULL, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT, NULL);
    if (h == INVALID_HANDLE_VALUE) {
        DWORD e = GetLastError();
        if (missing && is_missing(e)) *missing = 1;
        else set_win_err(err, cap, "open child failed", e);
    } else if (!verify_under(h, d->h, err, cap)) {
        CloseHandle(h);
        h = INVALID_HANDLE_VALUE;
    }
    free(wp);
    return h;
}

static HANDLE child_handle(WinDir *d, const char *name, DWORD access, char *err, int32_t cap) {
    return child_handle_try(d, name, access, NULL, err, cap);
}

int32_t pion_fs_dir_stat(int64_t h, const char *name, int32_t kind, int64_t *out, char *err, int32_t cap) {
    WinDir *d = dir_ptr(h);
    HANDLE file = d->h;
    int quiet = kind & FS_DIR_STAT_TRY;
    kind &= ~FS_DIR_STAT_TRY;
    if (kind == 1) {
        WCHAR *wp = child_path(d, name, err, cap);
        if (!wp) return -1;
        file = CreateFileW(wp, FILE_READ_ATTRIBUTES, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                           NULL, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, NULL);
        DWORD e = file == INVALID_HANDLE_VALUE ? GetLastError() : 0;
        free(wp);
        if (e && quiet && is_missing(e)) return FS_STAT_MISSING;
        if (e) set_win_err(err, cap, "stat child failed", e);
    } else if (kind) {
        int missing = 0;
        file = child_handle_try(d, name, 0, quiet ? &missing : NULL, err, cap);
        if (missing) return FS_STAT_MISSING;
    }
    if (file == INVALID_HANDLE_VALUE) return -1;
    DWORD e = 0;
    int ok = fill_from_handle(file, out, &e);
    if (kind) CloseHandle(file);
    if (!ok) set_win_err(err, cap, "directory metadata failed", e);
    return ok ? 0 : -1;
}

char *pion_fs_dir_list(int64_t h, int32_t meta, int64_t *len, char *err, int32_t cap) {
    WCHAR *wp = final_path(dir_ptr(h)->h);
    if (!wp) {
        set_win_err(err, cap, "directory name failed", GetLastError());
        return NULL;
    }
    return list_wide(wp, meta ? LIST_META : LIST_ENTRIES, len, err, cap);
}

int32_t pion_fs_dir_sync(int64_t h, char *err, int32_t cap) {
    int64_t meta[16];
    return pion_fs_dir_stat(h, NULL, 0, meta, err, cap);
}

int32_t pion_fs_dir_set_permissions(int64_t h, int64_t mode, char *err, int32_t cap) {
    if (mode < 0 || mode > 07777) {
        set_err(err, cap, PION_IOERR_INVALID_INPUT, "mode must be within 0..0o7777");
        return -1;
    }
    return pion_fs_std_fchmod((int64_t)(uintptr_t)dir_ptr(h)->h, (int32_t)mode, err, cap);
}

int32_t pion_fs_dir_create_dir(int64_t h, const char *name, int64_t mode, char *err, int32_t cap) {
    if (mode < 0 || mode > 07777) {
        set_err(err, cap, PION_IOERR_INVALID_INPUT, "mode must be within 0..0o7777");
        return -1;
    }
    WCHAR *wp = child_path(dir_ptr(h), name, err, cap);
    if (!wp) return -1;
    PSECURITY_DESCRIPTOR owner_sd = NULL;
    SECURITY_ATTRIBUTES sa;
    LPSECURITY_ATTRIBUTES lpsa = NULL;
    if ((mode & 077) == 0) {
        DWORD se = 0;
        if (!pion_win_sddl_alloc_sd(1, &owner_sd, &se)) {
            free(wp);
            set_win_err(err, cap, "owner-only security descriptor failed", se);
            return -1;
        }
        memset(&sa, 0, sizeof(sa));
        sa.nLength = sizeof(sa);
        sa.lpSecurityDescriptor = owner_sd;
        sa.bInheritHandle = FALSE;
        lpsa = &sa;
    }
    BOOL ok = CreateDirectoryW(wp, lpsa);
    if (!ok) set_win_err(err, cap, "create directory failed", GetLastError());
    if (owner_sd) LocalFree(owner_sd);
    free(wp);
    return ok ? 0 : -1;
}

static int remove_child(WinDir *d, const char *name, int want_dir, char *err, int32_t cap) {
    HANDLE h = child_handle(d, name, DELETE | FILE_WRITE_ATTRIBUTES, err, cap);
    if (h == INVALID_HANDLE_VALUE) return -1;
    FILE_ATTRIBUTE_TAG_INFO ti;
    DWORD e = 0;
    int ok = 0;
    if (!GetFileInformationByHandleEx(h, FileAttributeTagInfo, &ti, sizeof ti)) {
        set_win_err(err, cap, "child attributes failed", GetLastError());
    } else if (want_dir && (!(ti.FileAttributes & FILE_ATTRIBUTE_DIRECTORY) || reject_reparse(FS_O_NOFOLLOW, &ti))) {
        set_err(err, cap, PION_IOERR_NOT_A_DIRECTORY, "expected a directory");
    } else if (!want_dir && (ti.FileAttributes & FILE_ATTRIBUTE_DIRECTORY) && !reject_reparse(FS_O_NOFOLLOW, &ti)) {
        set_err(err, cap, PION_IOERR_IS_A_DIRECTORY, "expected a file");
    } else if (!(ok = delete_handle(h, &e))) {
        set_win_err(err, cap, "delete child failed", e);
    }
    CloseHandle(h);
    return ok ? 0 : -1;
}

int32_t pion_fs_dir_remove_file(int64_t h, const char *name, char *err, int32_t cap) {
    return remove_child(dir_ptr(h), name, 0, err, cap);
}

int32_t pion_fs_dir_remove_dir(int64_t h, const char *name, char *err, int32_t cap) {
    return remove_child(dir_ptr(h), name, 1, err, cap);
}

int32_t pion_fs_dir_utimes_now(int64_t h, const char *name, char *err, int32_t cap) {
    HANDLE file = child_handle(dir_ptr(h), name, FILE_WRITE_ATTRIBUTES, err, cap);
    if (file == INVALID_HANDLE_VALUE) return -1;
    FILETIME now;
    GetSystemTimeAsFileTime(&now);
    BOOL ok = SetFileTime(file, NULL, &now, &now);
    if (!ok) set_win_err(err, cap, "SetFileTime failed", GetLastError());
    CloseHandle(file);
    return ok ? 0 : -1;
}

/* Older filesystems may lack FileRenameInfoEx. Keep the verified source
 * handle even then, since a path-based retry could move a different entry. */
static int rename_classic(HANDLE file, const WCHAR *wp, int replace, DWORD *e) {
    size_t bytes = wcslen(wp) * sizeof(WCHAR);
    size_t size = sizeof(FILE_RENAME_INFO) + bytes;
    FILE_RENAME_INFO *ri = calloc(1, size);
    if (!ri) {
        *e = ERROR_NOT_ENOUGH_MEMORY;
        return 0;
    }
    ri->ReplaceIfExists = replace ? TRUE : FALSE;
    ri->FileNameLength = (DWORD)bytes;
    memcpy(ri->FileName, wp, bytes);
    BOOL ok = SetFileInformationByHandle(file, FileRenameInfo, ri, (DWORD)size);
    if (!ok) *e = GetLastError();
    free(ri);
    return ok;
}

static int rename_child(WinDir *src, const char *name, WinDir *dst, const char *to,
                        int replace, char *err, int32_t cap) {
    HANDLE file = child_handle(src, name, DELETE, err, cap);
    if (file == INVALID_HANDLE_VALUE) return -1;
    WCHAR *wp = child_path(dst, to, err, cap);
    int ok = 0;
    if (wp) {
        DWORD e = 0;
        char what[FS_DENIED_CTX_CAP] = "rename child failed";
        ok = rename_handle(file, wp, replace, &e, what);
        if (!ok && (e == ERROR_INVALID_PARAMETER || e == ERROR_NOT_SUPPORTED || e == ERROR_INVALID_FUNCTION))
            ok = rename_classic(file, wp, replace, &e);
        if (!ok) {
            set_win_err(err, cap, what, e);
            if (!replace && (e == ERROR_ALREADY_EXISTS || e == ERROR_FILE_EXISTS))
                pion_ioerr_tag(err, cap, PION_IOERR_ALREADY_EXISTS, e);
            if (!replace && (e == ERROR_NOT_SUPPORTED || e == ERROR_INVALID_FUNCTION || e == ERROR_CALL_NOT_IMPLEMENTED))
                pion_ioerr_tag(err, cap, PION_IOERR_UNSUPPORTED, e);
        }
        free(wp);
    }
    CloseHandle(file);
    return ok ? 0 : -1;
}

int32_t pion_fs_dir_rename(int64_t h, const char *name, int64_t dst, const char *to, char *err, int32_t cap) {
    return rename_child(dir_ptr(h), name, dir_ptr(dst), to, 1, err, cap);
}

int32_t pion_fs_dir_rename_noreplace(int64_t h, const char *name, int64_t dst, const char *to,
                                     char *err, int32_t cap) {
    return rename_child(dir_ptr(h), name, dir_ptr(dst), to, 0, err, cap);
}

int32_t pion_fs_dir_hard_link(int64_t h, const char *name, int64_t dst, const char *to, char *err, int32_t cap) {
    WinDir *src = dir_ptr(h);
    HANDLE file = child_handle(src, name, FILE_READ_DATA, err, cap);
    if (file == INVALID_HANDLE_VALUE) return -1;
    WCHAR *from = child_path(src, name, err, cap);
    WCHAR *target = from ? child_path(dir_ptr(dst), to, err, cap) : NULL;
    int ok = 0;
    if (target) {
        ok = CreateHardLinkW(target, from, NULL);
        if (!ok) set_win_err(err, cap, "CreateHardLinkW failed", GetLastError());
    }
    free(target);
    free(from);
    CloseHandle(file);
    return ok ? 0 : -1;
}

#endif /* _WIN32 */
