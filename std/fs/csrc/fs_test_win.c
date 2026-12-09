/* std/fs test-only helpers (Windows), linked only by `pionc test std/fs`
 * (`[link.test.windows]`). */
#ifdef _WIN32
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#include <winioctl.h>

#include <stdint.h>
#include <stdlib.h>

#ifndef SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE
#define SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE 0x2
#endif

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

/* 0 ok, -1 failed (no symlink privilege and Developer Mode off). */
int32_t pion_fs_test_symlink(const char *target, const char *link, int32_t is_dir) {
    WCHAR *wt = to_wide(target), *wl = to_wide(link);
    int32_t rc = -1;
    if (wt && wl) {
        for (WCHAR *p = wt; *p; p++) {
            if (*p == L'/') *p = L'\\';
        }
        DWORD fl = (is_dir ? SYMBOLIC_LINK_FLAG_DIRECTORY : 0);
        if (CreateSymbolicLinkW(wl, wt, fl | SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE) ||
            CreateSymbolicLinkW(wl, wt, fl)) {
            rc = 0;
        }
    }
    free(wt);
    free(wl);
    return rc;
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
#endif
