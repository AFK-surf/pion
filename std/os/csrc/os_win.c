/* std/os Windows glue (MSVC, MinGW-w64 and arm64 Windows; kernel32 + CRT
 * only): process identity, UTF-16 cwd/environment, raw binary stdin,
 * console detection and console control (Ctrl+C / Break / Close) events.
 * Linked only into programs that import `os` (`[link.windows] c_sources`). */
#ifdef _WIN32

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>

#include <fcntl.h>
#include <io.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>

static void set_err(char *buf, int32_t cap, const char *msg) {
    if (!buf || cap <= 0) return;
    snprintf(buf, (size_t)cap, "%s", msg ? msg : "unknown error");
}

static void set_win_err(char *buf, int32_t cap, const char *ctx, DWORD err) {
    if (!buf || cap <= 0) return;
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

/* `s` holds exactly `len` bytes with no embedded NUL. */
static int is_clean_cstr(const char *s, int32_t len) {
    return s && len >= 0 && strlen(s) == (size_t)len;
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

int32_t pion_os_is_windows(void) {
    return 1;
}

int32_t pion_os_pid(void) {
    return (int32_t)GetCurrentProcessId();
}

char *pion_os_current_exe(char *err_buf, int32_t err_cap) {
    DWORD cap = MAX_PATH;
    for (;;) {
        WCHAR *buf = (WCHAR *)malloc((size_t)cap * sizeof(WCHAR));
        if (!buf) {
            set_err(err_buf, err_cap, "out of memory");
            return NULL;
        }
        DWORD n = GetModuleFileNameW(NULL, buf, cap);
        if (n == 0) {
            DWORD e = GetLastError();
            free(buf);
            set_win_err(err_buf, err_cap, "GetModuleFileNameW failed", e);
            return NULL;
        }
        if (n < cap) {
            char *out = wide_to_utf8(buf);
            free(buf);
            if (!out) set_err(err_buf, err_cap, "executable path is not convertible to UTF-8");
            return out;
        }
        free(buf);
        if (cap >= 65536) {
            set_err(err_buf, err_cap, "executable path too long");
            return NULL;
        }
        cap *= 2;
    }
}

char *pion_os_cwd(char *err_buf, int32_t err_cap) {
    for (int tries = 0; tries < 4; tries++) {
        DWORD need = GetCurrentDirectoryW(0, NULL);
        if (need == 0) break;
        WCHAR *buf = (WCHAR *)malloc((size_t)need * sizeof(WCHAR));
        if (!buf) {
            set_err(err_buf, err_cap, "out of memory");
            return NULL;
        }
        DWORD n = GetCurrentDirectoryW(need, buf);
        if (n > 0 && n < need) {
            char *out = wide_to_utf8(buf);
            free(buf);
            if (!out) set_err(err_buf, err_cap, "out of memory");
            return out;
        }
        free(buf);
        if (n == 0) break;
    }
    set_win_err(err_buf, err_cap, "GetCurrentDirectoryW failed", GetLastError());
    return NULL;
}

int32_t pion_os_chdir(const char *path, int32_t len, char *err_buf, int32_t err_cap) {
    if (!is_clean_cstr(path, len) || len == 0) {
        set_err(err_buf, err_cap, "chdir: path must be non-empty and NUL-free");
        return -1;
    }
    WCHAR *w = utf8_to_wide(path);
    if (!w) {
        set_err(err_buf, err_cap, "chdir: path is not valid UTF-8");
        return -1;
    }
    BOOL ok = SetCurrentDirectoryW(w);
    DWORD e = ok ? 0 : GetLastError();
    free(w);
    if (!ok) {
        set_win_err(err_buf, err_cap, "SetCurrentDirectoryW failed", e);
        return -1;
    }
    return 0;
}

static WCHAR *checked_env_key(const char *key, int32_t klen, char *err_buf, int32_t err_cap) {
    if (!is_clean_cstr(key, klen) || klen == 0 || strchr(key, '=')) {
        set_err(err_buf, err_cap, "environment variable name must be non-empty and contain no '=' or NUL");
        return NULL;
    }
    WCHAR *w = utf8_to_wide(key);
    if (!w) set_err(err_buf, err_cap, "environment variable name is not valid UTF-8");
    return w;
}

int32_t pion_os_env_set(const char *key, int32_t klen, const char *val, int32_t vlen,
                        char *err_buf, int32_t err_cap) {
    if (!is_clean_cstr(val, vlen)) {
        set_err(err_buf, err_cap, "environment variable value must not contain NUL");
        return -1;
    }
    WCHAR *wk = checked_env_key(key, klen, err_buf, err_cap);
    if (!wk) return -1;
    WCHAR *wv = utf8_to_wide(val);
    if (!wv) {
        free(wk);
        set_err(err_buf, err_cap, "environment variable value is not valid UTF-8");
        return -1;
    }
    BOOL ok = SetEnvironmentVariableW(wk, wv);
    DWORD e = ok ? 0 : GetLastError();
    free(wk);
    free(wv);
    if (!ok) {
        set_win_err(err_buf, err_cap, "SetEnvironmentVariableW failed", e);
        return -1;
    }
    return 0;
}

int32_t pion_os_env_unset(const char *key, int32_t klen, char *err_buf, int32_t err_cap) {
    WCHAR *wk = checked_env_key(key, klen, err_buf, err_cap);
    if (!wk) return -1;
    BOOL ok = SetEnvironmentVariableW(wk, NULL);
    DWORD e = ok ? 0 : GetLastError();
    free(wk);
    if (!ok && e != ERROR_ENVVAR_NOT_FOUND) {
        set_win_err(err_buf, err_cap, "SetEnvironmentVariableW failed", e);
        return -1;
    }
    return 0;
}

/* Reads stdin until EOF in binary mode (no CRLF translation, no Ctrl+Z EOF),
 * through the same CRT `stdin` buffer `read_line` uses. */
uint8_t *pion_os_stdin_read_all(int32_t *len_out, char *err_buf, int32_t err_cap) {
    (void)_setmode(_fileno(stdin), _O_BINARY);
    size_t cap = 65536, len = 0;
    uint8_t *buf = (uint8_t *)malloc(cap);
    if (!buf) {
        set_err(err_buf, err_cap, "out of memory");
        return NULL;
    }
    for (;;) {
        if (len == cap) {
            if (cap >= (size_t)INT32_MAX / 2u) {
                free(buf);
                set_err(err_buf, err_cap, "stdin input exceeds 1 GiB");
                return NULL;
            }
            uint8_t *nb = (uint8_t *)realloc(buf, cap * 2u);
            if (!nb) {
                free(buf);
                set_err(err_buf, err_cap, "out of memory");
                return NULL;
            }
            buf = nb;
            cap *= 2u;
        }
        size_t n = fread(buf + len, 1, cap - len, stdin);
        len += n;
        if (n == 0) {
            if (ferror(stdin)) {
                clearerr(stdin);
                free(buf);
                set_err(err_buf, err_cap, "read stdin failed");
                return NULL;
            }
            break;
        }
    }
    *len_out = (int32_t)len;
    return buf;
}

/* MSYS2 / Cygwin terminals (mintty, Git Bash) are named pipes called
 * `\{msys,cygwin}-<hex>-pty<N>-{from,to}-master`, not consoles. */
static int is_msys_pty(HANDLE h) {
    if (GetFileType(h) != FILE_TYPE_PIPE) return 0;
    struct {
        DWORD len;
        WCHAR name[512];
    } info;
    memset(&info, 0, sizeof(info));
    if (!GetFileInformationByHandleEx(h, FileNameInfo, &info, (DWORD)sizeof(info))) return 0;
    size_t n = info.len / sizeof(WCHAR);
    if (n >= 512) n = 511;
    info.name[n] = L'\0';
    const WCHAR *s = info.name;
    if (wcsncmp(s, L"\\msys-", 6) != 0 && wcsncmp(s, L"\\cygwin-", 8) != 0) return 0;
    return wcsstr(s, L"-pty") != NULL && wcsstr(s, L"-master") != NULL;
}

int32_t pion_os_isatty(int32_t fd) {
    if (fd < 0 || fd > 2) return 0;
    intptr_t raw = _get_osfhandle(fd);
    if (raw == -1 || raw == -2 || raw == 0) return 0;
    HANDLE h = (HANDLE)raw;
    DWORD mode = 0;
    if (_isatty(fd) && GetConsoleMode(h, &mode)) return 1;
    return is_msys_pty(h) ? 1 : 0;
}

/* ---- Console control events ---------------------------------------------
 * The handler runs on a system-created thread: it records the first event
 * (Ctrl+C / Ctrl+Break -> 2 = SIGINT, Close / Logoff / Shutdown -> 15 =
 * SIGTERM) and signals a manual-reset event. Ctrl+C / Break are swallowed
 * (TRUE). For Close / Logoff / Shutdown Windows ends the process as soon as
 * the handler returns, so the handler blocks instead: the process keeps
 * running its cleanup until it exits by itself (or Windows' own deadline,
 * about 5 s for Close, ends it). */
static volatile LONG g_term_sig = 0;
static HANDLE g_term_ev = NULL;
static INIT_ONCE g_term_once = INIT_ONCE_STATIC_INIT;
static DWORD g_term_err = 0;

static BOOL WINAPI on_console_ctrl(DWORD type) {
    int interrupt = (type == CTRL_C_EVENT || type == CTRL_BREAK_EVENT);
    InterlockedCompareExchange(&g_term_sig, interrupt ? 2 : 15, 0);
    if (g_term_ev) SetEvent(g_term_ev);
    if (!interrupt) Sleep(INFINITE);
    return TRUE;
}

static BOOL CALLBACK install_once(PINIT_ONCE once, PVOID param, PVOID *ctx) {
    (void)once; (void)param; (void)ctx;
    HANDLE ev = CreateEventW(NULL, TRUE, FALSE, NULL);
    if (!ev) {
        g_term_err = GetLastError();
        return FALSE;
    }
    g_term_ev = ev;
    if (!SetConsoleCtrlHandler(on_console_ctrl, TRUE)) {
        g_term_err = GetLastError();
        g_term_ev = NULL;
        CloseHandle(ev);
        return FALSE;
    }
    return TRUE;
}

int32_t pion_os_install_terminate(char *err_buf, int32_t err_cap) {
    if (!InitOnceExecuteOnce(&g_term_once, install_once, NULL, NULL)) {
        set_win_err(err_buf, err_cap, "SetConsoleCtrlHandler failed", g_term_err);
        return -1;
    }
    return 0;
}

int32_t pion_os_terminated_signal(void) {
    return (int32_t)InterlockedCompareExchange(&g_term_sig, 0, 0);
}

int32_t pion_os_wait_terminated(int32_t timeout_ms) {
    int32_t s = pion_os_terminated_signal();
    if (s != 0) return s;
    if (!g_term_ev) {
        if (timeout_ms > 0) Sleep((DWORD)timeout_ms);
        return 0;
    }
    (void)WaitForSingleObject(g_term_ev, timeout_ms < 0 ? INFINITE : (DWORD)timeout_ms);
    return pion_os_terminated_signal();
}

/* Test hooks (not part of the Pion API). `_self`: run the registered handler
 * routine as Windows would for Ctrl+Break. `_group`: raise a real Ctrl+Break
 * in every process attached to the caller's console, the way a console's
 * Ctrl+C reaches a foreground job (only for a process owning a private
 * console, e.g. one `std/proc` spawned with CREATE_NO_WINDOW). */
int32_t pion_os_test_signal_self(int32_t sig) {
    (void)sig;
    if (!g_term_ev) return -1;
    on_console_ctrl(CTRL_BREAK_EVENT);
    return 0;
}

int32_t pion_os_test_signal_group(int32_t sig) {
    (void)sig;
    return GenerateConsoleCtrlEvent(CTRL_BREAK_EVENT, 0) ? 0 : -1;
}

#endif
