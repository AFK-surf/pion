/* std/proc test-only helpers (Windows), linked only by `pionc test std/proc`
 * (`[link.test.windows]`); see csrc/proc_test_posix.c. */
#ifdef _WIN32
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>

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

static char *to_utf8(const WCHAR *w) {
    int n = WideCharToMultiByte(CP_UTF8, 0, w, -1, NULL, 0, NULL, NULL);
    if (n <= 0) return NULL;
    char *s = (char *)malloc((size_t)n);
    if (s && WideCharToMultiByte(CP_UTF8, 0, w, -1, s, n, NULL, NULL) != n) {
        free(s);
        return NULL;
    }
    return s;
}

char *pion_proc_test_mkdtemp(const char *tag) {
    WCHAR base[MAX_PATH + 1];
    DWORD n = GetTempPathW(MAX_PATH + 1, base);
    if (n == 0 || n > MAX_PATH) return NULL;
    WCHAR *wtag = to_wide(tag);
    if (!wtag) return NULL;
    for (unsigned i = 0; i < 1000; i++) {
        WCHAR dir[MAX_PATH + 64];
        _snwprintf(dir, MAX_PATH + 63, L"%lspion-proc-%ls-%lu-%u", base, wtag,
                   (unsigned long)GetCurrentProcessId(), i);
        dir[MAX_PATH + 63] = L'\0';
        if (CreateDirectoryW(dir, NULL)) {
            free(wtag);
            return to_utf8(dir);
        }
        if (GetLastError() != ERROR_ALREADY_EXISTS) break;
    }
    free(wtag);
    return NULL;
}

int32_t pion_proc_test_write(const char *path, const uint8_t *data, int32_t len, int32_t mode) {
    (void)mode;
    WCHAR *wp = to_wide(path);
    if (!wp) return -1;
    HANDLE h = CreateFileW(wp, GENERIC_WRITE, 0, NULL, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
    free(wp);
    if (h == INVALID_HANDLE_VALUE) return -1;
    DWORD put = 0;
    BOOL ok = len == 0 || (WriteFile(h, data, (DWORD)len, &put, NULL) && put == (DWORD)len);
    CloseHandle(h);
    return ok ? 0 : -1;
}

int32_t pion_proc_test_mkdir(const char *path) {
    WCHAR *wp = to_wide(path);
    if (!wp) return -1;
    BOOL ok = CreateDirectoryW(wp, NULL);
    free(wp);
    return ok ? 0 : -1;
}

int32_t pion_proc_test_remove(const char *path) {
    WCHAR *wp = to_wide(path);
    if (!wp) return -1;
    DWORD a = GetFileAttributesW(wp);
    BOOL ok = a != INVALID_FILE_ATTRIBUTES &&
              ((a & FILE_ATTRIBUTE_DIRECTORY) ? RemoveDirectoryW(wp) : DeleteFileW(wp));
    free(wp);
    return ok ? 0 : -1;
}

int32_t pion_proc_test_exists(const char *path) {
    WCHAR *wp = to_wide(path);
    if (!wp) return 0;
    DWORD a = GetFileAttributesW(wp);
    free(wp);
    return a != INVALID_FILE_ATTRIBUTES ? 1 : 0;
}

int32_t pion_proc_test_setenv(const char *key, const char *value, int32_t unset) {
    WCHAR *wk = to_wide(key);
    WCHAR *wv = unset ? NULL : to_wide(value);
    BOOL ok = wk && (unset || wv) && SetEnvironmentVariableW(wk, unset ? NULL : wv);
    free(wk);
    free(wv);
    return ok ? 0 : -1;
}

char *pion_proc_test_getenv(const char *key) {
    WCHAR *wk = to_wide(key);
    if (!wk) return NULL;
    DWORD n = GetEnvironmentVariableW(wk, NULL, 0);
    char *out = NULL;
    if (n > 0) {
        WCHAR *v = (WCHAR *)malloc((size_t)n * sizeof(WCHAR));
        if (v && GetEnvironmentVariableW(wk, v, n) < n) out = to_utf8(v);
        free(v);
    }
    free(wk);
    return out;
}

int32_t pion_proc_test_getpid(void) {
    return (int32_t)GetCurrentProcessId();
}

int32_t pion_proc_test_note(const char *line) {
    fprintf(stderr, "%s\n", line);
    fflush(stderr);
    return 0;
}

int64_t pion_proc_test_sigmask(void) {
    return 0;
}

int32_t pion_proc_test_block(int32_t sig, int32_t block) {
    (void)sig;
    (void)block;
    return -1;
}
/* See the POSIX file. */
int64_t pion_proc_test_thread_cpu_ms(void) {
    FILETIME c, e, k, u;
    if (!GetThreadTimes(GetCurrentThread(), &c, &e, &k, &u)) return -1;
    uint64_t kt = ((uint64_t)k.dwHighDateTime << 32) | k.dwLowDateTime;
    uint64_t ut = ((uint64_t)u.dwHighDateTime << 32) | u.dwLowDateTime;
    return (int64_t)((kt + ut) / 10000u);
}

#endif /* _WIN32 */

/* See the POSIX file; Windows has nothing like reaping a child elsewhere. */
int32_t pion_proc_test_reap_behind(int32_t pid) {
    (void)pid;
    return 0;
}

int32_t pion_proc_test_is_apple(void) {
    return 0;
}

