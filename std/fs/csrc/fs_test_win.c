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

#endif
