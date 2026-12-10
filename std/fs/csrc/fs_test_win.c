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

#endif
