/* std/fs test-only helpers (Windows), linked only by `pionc test std/fs`
 * (`[link.test.windows]`). */
#ifdef _WIN32
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#include <winioctl.h>

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "pion_ioerr.h"

static WCHAR *to_wide(const char *s) {
    int n = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, s, -1, NULL, 0);
    if (n <= 0) return NULL;
    WCHAR *w = (WCHAR *)malloc((size_t)n * sizeof(WCHAR));
    if (w && MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, s, -1, w, n) != n) {
        free(w);
        return NULL;
    }
    return w;
}

/* Access at +123456700 ns, modification at -100 ns from the Unix epoch. */
int32_t pion_fs_test_subms(const char *path) {
    WCHAR *wp = to_wide(path);
    if (!wp) return -1;
    HANDLE h = CreateFileW(wp, FILE_WRITE_ATTRIBUTES, 0, NULL, OPEN_EXISTING, 0, NULL);
    free(wp);
    if (h == INVALID_HANDLE_VALUE) return -1;
    uint64_t epoch = 116444736000000000ULL;
    FILETIME at = {(DWORD)(epoch + 1234567), (DWORD)((epoch + 1234567) >> 32)};
    FILETIME mt = {(DWORD)(epoch - 1), (DWORD)((epoch - 1) >> 32)};
    BOOL ok = SetFileTime(h, NULL, &at, &mt);
    CloseHandle(h);
    return ok ? 0 : -1;
}

int32_t pion_fs_test_xattr(int64_t handle) {
    (void)handle;
    return 0;
}

int32_t pion_fs_test_chmod(const char *path, int32_t mode) {
    (void)path;
    (void)mode;
    return 0;
}

int32_t pion_fs_test_set_readonly(const char *path, int32_t ro) {
    WCHAR *wp = to_wide(path);
    if (!wp) return -1;
    DWORD a = GetFileAttributesW(wp);
    int32_t rc = -1;
    if (a != INVALID_FILE_ATTRIBUTES) {
        a = ro ? (a | FILE_ATTRIBUTE_READONLY) : (a & ~(DWORD)FILE_ATTRIBUTE_READONLY);
        if (a == 0) a = FILE_ATTRIBUTE_NORMAL;
        rc = SetFileAttributesW(wp, a) ? 0 : -1;
    }
    free(wp);
    return rc;
}

/* NTFS would zero-fill a 4 GiB gap on write: mark the file sparse first. */
int32_t pion_fs_test_make_sparse(int64_t h) {
    DWORD got = 0;
    return DeviceIoControl((HANDLE)(uintptr_t)h, FSCTL_SET_SPARSE, NULL, 0, NULL, 0, &got, NULL) ? 0 : -1;
}
/* Prints once, to stderr (kept in CI logs), whether this host could create
 * symlinks, i.e. whether the link-dependent test branches ran. */
int32_t pion_fs_test_note_links(int32_t ok, const char *err) {
    static int printed = 0;
    if (!printed) {
        printed = 1;
        if (ok) fprintf(stderr, "std/fs test: symlinks available, link tests RAN\n");
        else fprintf(stderr, "std/fs test: symlinks unavailable (%s), link tests SKIPPED\n", err ? err : "?");
        fflush(stderr);
    }
    return 0;
}
/* One greppable stderr line (kept in CI logs) for a test branch that could
 * not run on this host. */
int32_t pion_fs_test_note(const char *line) {
    fprintf(stderr, "%s\n", line);
    fflush(stderr);
    return 0;
}

/* copy_all's tree-changing hook is POSIX-only (Windows holds directories
 * open without delete sharing instead): nothing fires. */
int32_t pion_fs_test_copy_hook(int32_t on, const char *outside_dir, const char *outside_file) {
    (void)on;
    (void)outside_dir;
    (void)outside_file;
    return 0;
}

int32_t pion_fs_test_mkfifo(const char *path) {
    (void)path;
    return -1;
}

int32_t pion_fs_test_umask(void) {
    return 0;
}

/* A second name for the file at `path` (a hard link; NTFS). */
int32_t pion_fs_test_hard_link(const char *path, const char *link_path) {
    WCHAR *p = to_wide(path);
    WCHAR *l = to_wide(link_path);
    int ok = p && l && CreateHardLinkW(l, p, NULL);
    free(p);
    free(l);
    return ok ? 0 : -1;
}

#ifndef FSCTL_SET_REPARSE_POINT
#define FSCTL_SET_REPARSE_POINT 0x000900A4
#endif
#ifndef IO_REPARSE_TAG_MOUNT_POINT
#define IO_REPARSE_TAG_MOUNT_POINT 0xA0000003L
#endif

/* A directory junction `link` -> `target` (made absolute), as `mklink /J`
 * does: an empty directory given mount-point reparse data. No privilege
 * needed. 0 ok, -1 failure. */
int32_t pion_fs_test_make_junction(const char *target, const char *link) {
    WCHAR *wt = to_wide(target);
    WCHAR *wl = to_wide(link);
    int32_t rc = -1;
    WCHAR full[1024];
    DWORD n = wt ? GetFullPathNameW(wt, 1024, full, NULL) : 0;
    if (wl && n > 0 && n < 1000 && CreateDirectoryW(wl, NULL)) {
        WCHAR sub[1100];
        size_t sl = 4 + (size_t)n;
        memcpy(sub, L"\\??\\", 4 * sizeof(WCHAR));
        memcpy(sub + 4, full, ((size_t)n + 1) * sizeof(WCHAR));
        size_t subb = sl * sizeof(WCHAR), prb = (size_t)n * sizeof(WCHAR);
        size_t path_bytes = subb + sizeof(WCHAR) + prb + sizeof(WCHAR);
        size_t total = 8 + 8 + path_bytes;
        BYTE *buf = (BYTE *)calloc(1, total);
        if (buf) {
            DWORD tag = IO_REPARSE_TAG_MOUNT_POINT;
            WORD dl = (WORD)(8 + path_bytes), so = 0, sb = (WORD)subb, po = (WORD)(subb + sizeof(WCHAR)), pb = (WORD)prb;
            memcpy(buf, &tag, 4);
            memcpy(buf + 4, &dl, 2);
            memcpy(buf + 8, &so, 2);
            memcpy(buf + 10, &sb, 2);
            memcpy(buf + 12, &po, 2);
            memcpy(buf + 14, &pb, 2);
            memcpy(buf + 16, sub, subb);
            memcpy(buf + 16 + po, full, prb);
            HANDLE h = CreateFileW(wl, GENERIC_WRITE, 0, NULL, OPEN_EXISTING,
                                   FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT, NULL);
            DWORD got = 0;
            if (h != INVALID_HANDLE_VALUE) {
                if (DeviceIoControl(h, FSCTL_SET_REPARSE_POINT, buf, (DWORD)total, NULL, 0, &got, NULL)) rc = 0;
                CloseHandle(h);
            }
            free(buf);
        }
        if (rc != 0) RemoveDirectoryW(wl);
    }
    free(wt);
    free(wl);
    return rc;
}

/* Deterministic Windows contrast test for STATUS_DELETE_PENDING (0xC0000056)
 * and STATUS_FILE_DELETED (0xC0000123) vs genuine STATUS_ACCESS_DENIED
 * (0xC0000022) via pion_fs_std_delete_pending_hook / pion_fs_std_ntstatus_hook
 * (synchronous handle control, no wall-clock thresholds):
 *  1a. pion_fs_std_open on transient delete-pending: raw CreateFileW asserts
 *      winerr=5 + ntstatus=0xC0000056; hook closes h_hold on attempt==0;
 *      pion_fs_std_open retries past delete-pending -> NotFound (2), hook_calls==1.
 *  1b. pion_fs_std_open on persistent delete-pending: hook counts only ->
 *      PermissionDenied (5), hook_calls==12.
 *  1c. pion_fs_std_rename(..., replace=1) over transient delete-pending target:
 *      hook closes h_hold on attempt==0 -> rename succeeds (0), hook_calls==1.
 *  1d. pion_fs_std_open on transient STATUS_FILE_DELETED (injected 0xC0000123):
 *      hook closes h_hold and clears ntstatus hook on attempt==0 ->
 *      NotFound (2), hook_calls==1.
 *  1e. pion_fs_std_open on persistent STATUS_FILE_DELETED (injected 0xC0000123):
 *      h_held stays open and ntstatus hook keeps returning 0xC0000123 ->
 *      PermissionDenied (5), winerr==5, hook_calls==12, diagnostic tagged
 *      (STATUS_FILE_DELETED).
 *  2.  Genuine read-only STATUS_ACCESS_DENIED: raw CreateFileW asserts
 *      winerr=5 + ntstatus=0xC0000022; pion_fs_std_open(..., FS_O_WRITE) ->
 *      PermissionDenied (5), hook_calls==0.
 * Returns 0 on success, negative error code on failure. */
extern int64_t pion_fs_std_open(const char *path, int32_t len, int32_t flags, int32_t mode,
                                char *err_buf, int32_t err_cap);
extern int32_t pion_fs_std_rename(const char *from, int32_t flen, const char *to, int32_t tlen,
                                  char *err_buf, int32_t err_cap);
extern void (*pion_fs_std_delete_pending_hook)(int attempt);
extern uint32_t (*pion_fs_std_ntstatus_hook)(void);

typedef LONG (WINAPI *TestRtlGetLastNtStatusFn)(void);

static int g_dp_hook_calls = 0;
static HANDLE g_dp_hook_close_handle = INVALID_HANDLE_VALUE;

static uint32_t fd_test_ntstatus_hook(void) {
    return 0xC0000123u;
}

static void dp_test_hook(int attempt) {
    g_dp_hook_calls++;
    if (attempt == 0 && g_dp_hook_close_handle != INVALID_HANDLE_VALUE) {
        CloseHandle(g_dp_hook_close_handle);
        g_dp_hook_close_handle = INVALID_HANDLE_VALUE;
        pion_fs_std_ntstatus_hook = NULL;
    }
}

static void read_ioerr_hdr(const char *rec, int64_t *kind, int64_t *code) {
    memcpy(kind, rec, sizeof(*kind));
    memcpy(code, rec + 8, sizeof(*code));
}

/* Mark `h` delete-pending via classic non-POSIX FileDispositionInfo so the
 * directory entry remains visible in STATUS_DELETE_PENDING until CloseHandle
 * (DeleteFileW on Windows Server 2025 uses POSIX semantics and unlinks at once). */
static BOOL mark_delete_pending(HANDLE h) {
    FILE_DISPOSITION_INFO di;
    di.DeleteFile = TRUE;
    return SetFileInformationByHandle(h, FileDispositionInfo, &di, sizeof di);
}

int32_t pion_fs_test_delete_pending_vs_denied(const char *dir) {
    HMODULE ntdll = GetModuleHandleW(L"ntdll.dll");
    FARPROC fp = ntdll ? GetProcAddress(ntdll, "RtlGetLastNtStatus") : NULL;
    TestRtlGetLastNtStatusFn get_ntstatus = fp ? (TestRtlGetLastNtStatusFn)(uintptr_t)fp : NULL;
    if (!get_ntstatus) {
        fprintf(stderr, "std/fs test: RtlGetLastNtStatus unavailable\n");
        return -1;
    }

    char p1[1024], p2[1024], p3[1024], p4s[1024], p4d[1024], p5[1024], p6[1024];
    int n1 = snprintf(p1, sizeof p1, "%s\\dp_transient.txt", dir);
    int n2 = snprintf(p2, sizeof p2, "%s\\dp_held.txt", dir);
    int n3 = snprintf(p3, sizeof p3, "%s\\ro_denied.txt", dir);
    int n4s = snprintf(p4s, sizeof p4s, "%s\\dp_ren_src.txt", dir);
    int n4d = snprintf(p4d, sizeof p4d, "%s\\dp_ren_dst.txt", dir);
    int n5 = snprintf(p5, sizeof p5, "%s\\fd_transient.txt", dir);
    int n6 = snprintf(p6, sizeof p6, "%s\\fd_held.txt", dir);
    if (n1 <= 0 || n1 >= (int)sizeof p1 || n2 <= 0 || n2 >= (int)sizeof p2 ||
        n3 <= 0 || n3 >= (int)sizeof p3 || n4s <= 0 || n4s >= (int)sizeof p4s ||
        n4d <= 0 || n4d >= (int)sizeof p4d || n5 <= 0 || n5 >= (int)sizeof p5 ||
        n6 <= 0 || n6 >= (int)sizeof p6) {
        return -2;
    }

    WCHAR *w1 = to_wide(p1);
    WCHAR *w2 = to_wide(p2);
    WCHAR *w3 = to_wide(p3);
    WCHAR *w4s = to_wide(p4s);
    WCHAR *w4d = to_wide(p4d);
    WCHAR *w5 = to_wide(p5);
    WCHAR *w6 = to_wide(p6);
    if (!w1 || !w2 || !w3 || !w4s || !w4d || !w5 || !w6) {
        free(w1);
        free(w2);
        free(w3);
        free(w4s);
        free(w4d);
        free(w5);
        free(w6);
        return -3;
    }

    int32_t rc = 0;
    char err_buf[PION_IOERR_RECORD_CAP];
    const DWORD share_all = FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE;

    /* 1a. pion_fs_std_open: transient STATUS_DELETE_PENDING -> NotFound (2), hook_calls == 1. */
    HANDLE h_hold = CreateFileW(w1, GENERIC_READ | GENERIC_WRITE | DELETE, share_all, NULL,
                                CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
    if (h_hold == INVALID_HANDLE_VALUE) {
        rc = -10;
        goto done;
    }
    if (!mark_delete_pending(h_hold)) {
        CloseHandle(h_hold);
        rc = -11;
        goto done;
    }
    HANDLE probe = CreateFileW(w1, GENERIC_READ, share_all, NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
    if (probe != INVALID_HANDLE_VALUE) {
        CloseHandle(probe);
        CloseHandle(h_hold);
        rc = -12;
        goto done;
    }
    DWORD raw_err = GetLastError();
    uint32_t raw_nts = (uint32_t)get_ntstatus();
    if (raw_err != ERROR_ACCESS_DENIED || raw_nts != 0xC0000056u) {
        fprintf(stderr, "std/fs test: transient probe got winerr=%lu ntstatus=0x%08x (want 5 / 0xC0000056)\n",
                (unsigned long)raw_err, raw_nts);
        CloseHandle(h_hold);
        rc = -13;
        goto done;
    }
    g_dp_hook_calls = 0;
    g_dp_hook_close_handle = h_hold;
    pion_fs_std_delete_pending_hook = dp_test_hook;
    memset(err_buf, 0, sizeof err_buf);
    int64_t fd1 = pion_fs_std_open(p1, (int32_t)n1, 1 /* FS_O_READ */, 0644, err_buf, (int32_t)sizeof err_buf);
    pion_fs_std_delete_pending_hook = NULL;
    if (g_dp_hook_close_handle != INVALID_HANDLE_VALUE) {
        CloseHandle(g_dp_hook_close_handle);
        g_dp_hook_close_handle = INVALID_HANDLE_VALUE;
    }
    if (fd1 >= 0) {
        CloseHandle((HANDLE)(uintptr_t)fd1);
        rc = -14;
        goto done;
    }
    int64_t kind1 = -1, code1 = -1;
    read_ioerr_hdr(err_buf, &kind1, &code1);
    fprintf(stderr, "std/fs test: 1a transient open probe=(winerr=%lu, ntstatus=0x%08x) -> kind=%lld winerr=%lld hook_calls=%d\n",
            (unsigned long)raw_err, raw_nts, (long long)kind1, (long long)code1, g_dp_hook_calls);
    fflush(stderr);
    if (kind1 != PION_IOERR_NOT_FOUND || code1 != ERROR_FILE_NOT_FOUND || g_dp_hook_calls != 1) {
        rc = -15;
        goto done;
    }

    /* 1b. pion_fs_std_open: persistent STATUS_DELETE_PENDING -> PermissionDenied (5), hook_calls == 12. */
    HANDLE h_held = CreateFileW(w2, GENERIC_READ | GENERIC_WRITE | DELETE, share_all, NULL,
                                CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
    if (h_held == INVALID_HANDLE_VALUE) {
        rc = -20;
        goto done;
    }
    if (!mark_delete_pending(h_held)) {
        CloseHandle(h_held);
        rc = -21;
        goto done;
    }
    g_dp_hook_calls = 0;
    g_dp_hook_close_handle = INVALID_HANDLE_VALUE;
    pion_fs_std_delete_pending_hook = dp_test_hook;
    memset(err_buf, 0, sizeof err_buf);
    int64_t fd2 = pion_fs_std_open(p2, (int32_t)n2, 1 /* FS_O_READ */, 0644, err_buf, (int32_t)sizeof err_buf);
    pion_fs_std_delete_pending_hook = NULL;
    CloseHandle(h_held);
    if (fd2 >= 0) {
        CloseHandle((HANDLE)(uintptr_t)fd2);
        rc = -22;
        goto done;
    }
    int64_t kind2 = -1, code2 = -1;
    read_ioerr_hdr(err_buf, &kind2, &code2);
    fprintf(stderr, "std/fs test: 1b persistent open -> kind=%lld winerr=%lld hook_calls=%d\n",
            (long long)kind2, (long long)code2, g_dp_hook_calls);
    fflush(stderr);
    if (kind2 != PION_IOERR_PERMISSION_DENIED || code2 != ERROR_ACCESS_DENIED || g_dp_hook_calls != 12 ||
        !strstr(err_buf + PION_IOERR_HDR, "CreateFileW failed (STATUS_DELETE_PENDING) (last_ntstatus=0xc0000056, retries=12) (winerr=5)")) {
        rc = -23;
        goto done;
    }

    /* 1c. pion_fs_std_rename(..., replace=1) over transient STATUS_DELETE_PENDING target -> ok (0), hook_calls == 1. */
    HANDLE h_src = CreateFileW(w4s, GENERIC_WRITE, share_all, NULL, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
    if (h_src == INVALID_HANDLE_VALUE) {
        rc = -40;
        goto done;
    }
    CloseHandle(h_src);
    HANDLE h_dst = CreateFileW(w4d, GENERIC_READ | GENERIC_WRITE | DELETE, share_all, NULL,
                               CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
    if (h_dst == INVALID_HANDLE_VALUE) {
        DeleteFileW(w4s);
        rc = -41;
        goto done;
    }
    if (!mark_delete_pending(h_dst)) {
        CloseHandle(h_dst);
        DeleteFileW(w4s);
        rc = -42;
        goto done;
    }
    g_dp_hook_calls = 0;
    g_dp_hook_close_handle = h_dst;
    pion_fs_std_delete_pending_hook = dp_test_hook;
    memset(err_buf, 0, sizeof err_buf);
    int32_t rrc = pion_fs_std_rename(p4s, (int32_t)n4s, p4d, (int32_t)n4d, err_buf, (int32_t)sizeof err_buf);
    pion_fs_std_delete_pending_hook = NULL;
    if (g_dp_hook_close_handle != INVALID_HANDLE_VALUE) {
        CloseHandle(g_dp_hook_close_handle);
        g_dp_hook_close_handle = INVALID_HANDLE_VALUE;
    }
    fprintf(stderr, "std/fs test: 1c transient rename -> rc=%d hook_calls=%d\n", rrc, g_dp_hook_calls);
    fflush(stderr);
    DeleteFileW(w4s);
    DeleteFileW(w4d);
    if (rrc != 0 || g_dp_hook_calls != 1) {
        rc = -43;
        goto done;
    }

    /* 1d. pion_fs_std_open: transient STATUS_FILE_DELETED (0xC0000123) -> NotFound (2), hook_calls == 1. */
    HANDLE h_fd_hold = CreateFileW(w5, GENERIC_READ | GENERIC_WRITE | DELETE, share_all, NULL,
                                   CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
    if (h_fd_hold == INVALID_HANDLE_VALUE) {
        rc = -50;
        goto done;
    }
    if (!mark_delete_pending(h_fd_hold)) {
        CloseHandle(h_fd_hold);
        rc = -51;
        goto done;
    }
    HANDLE fd_probe = CreateFileW(w5, GENERIC_READ, share_all, NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
    if (fd_probe != INVALID_HANDLE_VALUE) {
        CloseHandle(fd_probe);
        CloseHandle(h_fd_hold);
        rc = -52;
        goto done;
    }
    DWORD fd_raw_err = GetLastError();
    uint32_t fd_raw_nts = (uint32_t)get_ntstatus();
    if (fd_raw_err != ERROR_ACCESS_DENIED || fd_raw_nts != 0xC0000056u) {
        fprintf(stderr, "std/fs test: 1d probe got winerr=%lu ntstatus=0x%08x (want 5 / 0xC0000056)\n",
                (unsigned long)fd_raw_err, fd_raw_nts);
        CloseHandle(h_fd_hold);
        rc = -53;
        goto done;
    }
    g_dp_hook_calls = 0;
    g_dp_hook_close_handle = h_fd_hold;
    pion_fs_std_ntstatus_hook = fd_test_ntstatus_hook;
    pion_fs_std_delete_pending_hook = dp_test_hook;
    memset(err_buf, 0, sizeof err_buf);
    int64_t fd5 = pion_fs_std_open(p5, (int32_t)n5, 1 /* FS_O_READ */, 0644, err_buf, (int32_t)sizeof err_buf);
    pion_fs_std_delete_pending_hook = NULL;
    pion_fs_std_ntstatus_hook = NULL;
    if (g_dp_hook_close_handle != INVALID_HANDLE_VALUE) {
        CloseHandle(g_dp_hook_close_handle);
        g_dp_hook_close_handle = INVALID_HANDLE_VALUE;
    }
    if (fd5 >= 0) {
        CloseHandle((HANDLE)(uintptr_t)fd5);
        rc = -54;
        goto done;
    }
    int64_t kind5 = -1, code5 = -1;
    read_ioerr_hdr(err_buf, &kind5, &code5);
    fprintf(stderr, "std/fs test: 1d transient STATUS_FILE_DELETED open -> kind=%lld winerr=%lld hook_calls=%d\n",
            (long long)kind5, (long long)code5, g_dp_hook_calls);
    fflush(stderr);
    if (kind5 != PION_IOERR_NOT_FOUND || code5 != ERROR_FILE_NOT_FOUND || g_dp_hook_calls != 1) {
        rc = -55;
        goto done;
    }

    /* 1e. pion_fs_std_open: persistent STATUS_FILE_DELETED (0xC0000123) -> PermissionDenied (5), hook_calls == 12. */
    HANDLE h_fd_held = CreateFileW(w6, GENERIC_READ | GENERIC_WRITE | DELETE, share_all, NULL,
                                   CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
    if (h_fd_held == INVALID_HANDLE_VALUE) {
        rc = -60;
        goto done;
    }
    if (!mark_delete_pending(h_fd_held)) {
        CloseHandle(h_fd_held);
        rc = -61;
        goto done;
    }
    g_dp_hook_calls = 0;
    g_dp_hook_close_handle = INVALID_HANDLE_VALUE;
    pion_fs_std_ntstatus_hook = fd_test_ntstatus_hook;
    pion_fs_std_delete_pending_hook = dp_test_hook;
    memset(err_buf, 0, sizeof err_buf);
    int64_t fd6 = pion_fs_std_open(p6, (int32_t)n6, 1 /* FS_O_READ */, 0644, err_buf, (int32_t)sizeof err_buf);
    pion_fs_std_delete_pending_hook = NULL;
    pion_fs_std_ntstatus_hook = NULL;
    CloseHandle(h_fd_held);
    if (fd6 >= 0) {
        CloseHandle((HANDLE)(uintptr_t)fd6);
        rc = -62;
        goto done;
    }
    int64_t kind6 = -1, code6 = -1;
    read_ioerr_hdr(err_buf, &kind6, &code6);
    fprintf(stderr, "std/fs test: 1e persistent STATUS_FILE_DELETED open -> kind=%lld winerr=%lld hook_calls=%d\n",
            (long long)kind6, (long long)code6, g_dp_hook_calls);
    fflush(stderr);
    if (kind6 != PION_IOERR_PERMISSION_DENIED || code6 != ERROR_ACCESS_DENIED || g_dp_hook_calls != 12 ||
        !strstr(err_buf + PION_IOERR_HDR, "CreateFileW failed (STATUS_FILE_DELETED) (last_ntstatus=0xc0000123, retries=12) (winerr=5)")) {
        rc = -63;
        goto done;
    }

    /* 2. Genuine STATUS_ACCESS_DENIED (read-only file) -> PermissionDenied (5), hook_calls == 0. */
    HANDLE h_ro = CreateFileW(w3, GENERIC_WRITE, share_all, NULL, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
    if (h_ro == INVALID_HANDLE_VALUE) {
        rc = -30;
        goto done;
    }
    CloseHandle(h_ro);
    if (!SetFileAttributesW(w3, FILE_ATTRIBUTE_READONLY)) {
        DeleteFileW(w3);
        rc = -31;
        goto done;
    }
    HANDLE ro_probe = CreateFileW(w3, GENERIC_WRITE, share_all, NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
    if (ro_probe != INVALID_HANDLE_VALUE) {
        CloseHandle(ro_probe);
        SetFileAttributesW(w3, FILE_ATTRIBUTE_NORMAL);
        DeleteFileW(w3);
        rc = -32;
        goto done;
    }
    DWORD ro_err = GetLastError();
    uint32_t ro_nts = (uint32_t)get_ntstatus();
    if (ro_err != ERROR_ACCESS_DENIED || ro_nts != 0xC0000022u) {
        fprintf(stderr, "std/fs test: readonly probe got winerr=%lu ntstatus=0x%08x (want 5 / 0xC0000022)\n",
                (unsigned long)ro_err, ro_nts);
        SetFileAttributesW(w3, FILE_ATTRIBUTE_NORMAL);
        DeleteFileW(w3);
        rc = -33;
        goto done;
    }
    g_dp_hook_calls = 0;
    g_dp_hook_close_handle = INVALID_HANDLE_VALUE;
    pion_fs_std_delete_pending_hook = dp_test_hook;
    memset(err_buf, 0, sizeof err_buf);
    int64_t fdr = pion_fs_std_open(p3, (int32_t)n3, 2 /* FS_O_WRITE */, 0644, err_buf, (int32_t)sizeof err_buf);
    pion_fs_std_delete_pending_hook = NULL;
    SetFileAttributesW(w3, FILE_ATTRIBUTE_NORMAL);
    DeleteFileW(w3);
    if (fdr >= 0) {
        CloseHandle((HANDLE)(uintptr_t)fdr);
        rc = -34;
        goto done;
    }
    int64_t kr = -1, cr = -1;
    read_ioerr_hdr(err_buf, &kr, &cr);
    fprintf(stderr, "std/fs test: 2 genuine STATUS_ACCESS_DENIED probe=(winerr=%lu, ntstatus=0x%08x) -> kind=%lld winerr=%lld hook_calls=%d\n",
            (unsigned long)ro_err, ro_nts, (long long)kr, (long long)cr, g_dp_hook_calls);
    fflush(stderr);
    if (kr != PION_IOERR_PERMISSION_DENIED || cr != ERROR_ACCESS_DENIED || g_dp_hook_calls != 0 ||
        !strstr(err_buf + PION_IOERR_HDR, "CreateFileW failed (last_ntstatus=0xc0000022, retries=0) (winerr=5)")) {
        rc = -35;
        goto done;
    }

done:
    pion_fs_std_delete_pending_hook = NULL;
    pion_fs_std_ntstatus_hook = NULL;
    if (g_dp_hook_close_handle != INVALID_HANDLE_VALUE) {
        CloseHandle(g_dp_hook_close_handle);
        g_dp_hook_close_handle = INVALID_HANDLE_VALUE;
    }
    free(w1);
    free(w2);
    free(w3);
    free(w4s);
    free(w4d);
    free(w5);
    free(w6);
    return rc;
}

/* Whether the page holding `at` is mapped. */
int32_t pion_fs_test_is_mapped(int64_t at) {
    MEMORY_BASIC_INFORMATION mi;
    return VirtualQuery((void *)(uintptr_t)at, &mi, sizeof mi) != 0 && mi.State == MEM_COMMIT;
}

#endif
