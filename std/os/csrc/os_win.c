/* std/os Windows glue (MSVC, MinGW-w64 and arm64 Windows; kernel32 + CRT
 * only): process identity, UTF-16 cwd/environment, raw binary stdin,
 * raw stdout/stderr (UTF-16 console writes), console detection, console
 * control (Ctrl+C / Break / Close) events for termination and signal_notify,
 * exit, system information, the local UTC offset, process memory and
 * thread CPU time.
 * Linked only into programs that import `os` (`[link.windows] c_sources`). */
#ifdef _WIN32

/* Ex uses the system zone's rules for the requested year. Some MinGW
 * headers hide its declaration at their default target level. */
#if !defined(_WIN32_WINNT) || _WIN32_WINNT < 0x0602
#undef _WIN32_WINNT
#define _WIN32_WINNT 0x0602
#endif
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
/* K32GetProcessMemoryInfo lives in kernel32 (Windows 7+): no psapi.lib. */
#ifndef PSAPI_VERSION
#define PSAPI_VERSION 2
#endif
#include <psapi.h>

#include <fcntl.h>
#include <io.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>

#include "pion_ioerr.h"

/* Every error fills a std/ioerr record (`pion_ioerr.h`): kind, raw code and
 * message. */
static void set_err_k(char *buf, int32_t cap, int32_t kind, int64_t code, const char *msg) {
    pion_ioerr_set(buf, cap, kind, code, msg);
}

static void set_err(char *buf, int32_t cap, const char *msg) {
    set_err_k(buf, cap, PION_IOERR_OTHER, 0, msg);
}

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

/* Clears the CRT's error numbers right before a stdio call. */
#define CRT_ERR_CLEAR() \
    do { \
        errno = 0; \
        _doserrno = 0; \
    } while (0)

/* A failed CRT stdio call (`fflush`, `fread`): the Win32 code the CRT kept in
 * `_doserrno` when it has one, else its `errno`, else `Other`. `de` and `e`
 * are read right after the failed call, before any cleanup can change them. */
static void crt_err(char *rec, int32_t cap, const char *ctx, DWORD de, int e) {
    if (de != 0) {
        set_win_err(rec, cap, ctx, de);
    } else {
        set_err_k(rec, cap, e ? pion_ioerr_kind_from_errno(e) : PION_IOERR_OTHER, e, ctx);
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

int32_t pion_os_getuid(void) {
    return -1;
}

int32_t pion_os_geteuid(void) {
    return -1;
}

int32_t pion_os_getpgrp(void) {
    return -1;
}

int32_t pion_os_pid(void) {
    return (int32_t)GetCurrentProcessId();
}

char *pion_os_current_exe(char *err_buf, int32_t err_cap) {
    DWORD cap = MAX_PATH;
    for (;;) {
        WCHAR *buf = (WCHAR *)malloc((size_t)cap * sizeof(WCHAR));
        if (!buf) {
            set_err_k(err_buf, err_cap, PION_IOERR_OUT_OF_MEMORY, 0, "out of memory");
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
            /* wide_to_utf8 fails only when out of memory (an unpaired
             * surrogate becomes U+FFFD). */
            if (!out) set_err_k(err_buf, err_cap, PION_IOERR_OUT_OF_MEMORY, 0, "out of memory");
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
    DWORD gle = 0;
    for (int tries = 0; tries < 4; tries++) {
        DWORD need = GetCurrentDirectoryW(0, NULL);
        if (need == 0) {
            gle = GetLastError();
            break;
        }
        WCHAR *buf = (WCHAR *)malloc((size_t)need * sizeof(WCHAR));
        if (!buf) {
            set_err_k(err_buf, err_cap, PION_IOERR_OUT_OF_MEMORY, 0, "out of memory");
            return NULL;
        }
        DWORD n = GetCurrentDirectoryW(need, buf);
        if (n == 0) gle = GetLastError(); /* before free() can change it */
        if (n > 0 && n < need) {
            char *out = wide_to_utf8(buf);
            free(buf);
            if (!out) set_err_k(err_buf, err_cap, PION_IOERR_OUT_OF_MEMORY, 0, "out of memory");
            return out;
        }
        free(buf);
        if (n == 0) break;
    }
    set_win_err(err_buf, err_cap, "GetCurrentDirectoryW failed", gle);
    return NULL;
}

int32_t pion_os_chdir(const char *path, int32_t len, char *err_buf, int32_t err_cap) {
    if (!is_clean_cstr(path, len) || len == 0) {
        set_err_k(err_buf, err_cap, PION_IOERR_INVALID_INPUT, 0, "chdir: path must be non-empty and NUL-free");
        return -1;
    }
    WCHAR *w = utf8_to_wide(path);
    if (!w) {
        set_err_k(err_buf, err_cap, PION_IOERR_INVALID_INPUT, 0, "chdir: path is not valid UTF-8");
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
        set_err_k(err_buf, err_cap, PION_IOERR_INVALID_INPUT, 0, "environment variable name must be non-empty and contain no '=' or NUL");
        return NULL;
    }
    WCHAR *w = utf8_to_wide(key);
    if (!w) set_err_k(err_buf, err_cap, PION_IOERR_INVALID_INPUT, 0, "environment variable name is not valid UTF-8");
    return w;
}

int32_t pion_os_env_set(const char *key, int32_t klen, const char *val, int32_t vlen,
                        char *err_buf, int32_t err_cap) {
    if (!is_clean_cstr(val, vlen)) {
        set_err_k(err_buf, err_cap, PION_IOERR_INVALID_INPUT, 0, "environment variable value must not contain NUL");
        return -1;
    }
    WCHAR *wk = checked_env_key(key, klen, err_buf, err_cap);
    if (!wk) return -1;
    WCHAR *wv = utf8_to_wide(val);
    if (!wv) {
        free(wk);
        set_err_k(err_buf, err_cap, PION_IOERR_INVALID_INPUT, 0, "environment variable value is not valid UTF-8");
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

/* The runtime's stdin reader (pion_rt.c), whose buffer `io_read_line` fills. */
extern int64_t pion_world_stdin_read(void *buf, int64_t max, int32_t sticky);

/* Reads stdin until EOF; the runtime reads in binary mode (no CRLF translation,
 * no Ctrl+Z EOF). */
uint8_t *pion_os_stdin_read_all(int64_t max, int32_t *len_out, char *err_buf, int32_t err_cap) {
    /* More than `max` bytes (`max` + 1 read) is FileTooLarge; `max` <= 1 GiB
     * keeps the length an int32_t. */
    if (max < 0) max = 0;
    if (max > (int64_t)1 << 30) max = (int64_t)1 << 30;
    size_t limit = (size_t)max + 1u;
    size_t cap = limit < 65536u ? limit : 65536u, len = 0;
    char too_large[64];
    snprintf(too_large, sizeof(too_large), "stdin input exceeds %lld bytes", (long long)max);
    uint8_t *buf = (uint8_t *)malloc(cap);
    if (!buf) {
        set_err_k(err_buf, err_cap, PION_IOERR_OUT_OF_MEMORY, 0, "out of memory");
        return NULL;
    }
    for (;;) {
        if (len == cap) {
            size_t ncap = cap * 2u > limit ? limit : cap * 2u;
            uint8_t *nb = (uint8_t *)realloc(buf, ncap);
            if (!nb) {
                free(buf);
                set_err_k(err_buf, err_cap, PION_IOERR_OUT_OF_MEMORY, 0, "out of memory");
                return NULL;
            }
            buf = nb;
            cap = ncap;
        }
        CRT_ERR_CLEAR();
        int64_t n = pion_world_stdin_read(buf + len, (int64_t)(cap - len), 1);
        if (n < 0) {
            DWORD read_de = (DWORD)_doserrno;
            int read_e = errno;
            free(buf);
            crt_err(err_buf, err_cap, "read stdin failed", read_de, read_e);
            return NULL;
        }
        if (n == 0) break;
        len += (size_t)n;
        if (len > (size_t)max) {
            free(buf);
            set_err_k(err_buf, err_cap, PION_IOERR_FILE_TOO_LARGE, 0, too_large);
            return NULL;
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
 * One handler routine serves both the termination API and `signal_notify`.
 * It runs on a system-created thread: Ctrl+C / Ctrl+Break map to 2 = SIGINT,
 * Close / Logoff / Shutdown to 15 = SIGTERM. When neither API wants the
 * event it returns FALSE (the default handler ends the process). Otherwise
 * termination records the first event and signals a manual-reset event, and
 * a subscribed event is queued (repeats merge while queued) for
 * `signal_wait`. Ctrl+C / Break are swallowed (TRUE). For Close / Logoff /
 * Shutdown Windows ends the process as soon as the handler returns, so the
 * handler blocks instead: the process keeps running its cleanup until it
 * exits by itself (or Windows' own deadline, about 5 s for Close, ends it). */
static volatile LONG g_term_sig = 0;
static HANDLE g_term_ev = NULL;
static INIT_ONCE g_term_once = INIT_ONCE_STATIC_INIT;
static DWORD g_term_err = 0;

static INIT_ONCE g_ctrl_once = INIT_ONCE_STATIC_INIT;
static DWORD g_ctrl_err = 0;
static SRWLOCK g_sig_lock = SRWLOCK_INIT;
static HANDLE g_notify_ev = NULL;     /* manual-reset: set while the queue is non-empty */
static int g_notify_int = 0;          /* SIGINT subscribed */
static int g_notify_term = 0;         /* SIGTERM subscribed */
static int g_queue[2];                /* FIFO of distinct pending signals */
static int g_queue_len = 0;

static int queue_has(int sig) {
    for (int i = 0; i < g_queue_len; i++) {
        if (g_queue[i] == sig) return 1;
    }
    return 0;
}

static void queue_drop(int sig) {
    int j = 0;
    for (int i = 0; i < g_queue_len; i++) {
        if (g_queue[i] != sig) g_queue[j++] = g_queue[i];
    }
    g_queue_len = j;
    if (g_queue_len == 0 && g_notify_ev) ResetEvent(g_notify_ev);
}

static BOOL WINAPI on_console_ctrl(DWORD type) {
    int interrupt = (type == CTRL_C_EVENT || type == CTRL_BREAK_EVENT);
    int sig = interrupt ? 2 : 15;
    int handled = 0;
    if (g_term_ev) {
        InterlockedCompareExchange(&g_term_sig, sig, 0);
        SetEvent(g_term_ev);
        handled = 1;
    }
    AcquireSRWLockExclusive(&g_sig_lock);
    if (interrupt ? g_notify_int : g_notify_term) {
        if (!queue_has(sig) && g_queue_len < 2) g_queue[g_queue_len++] = sig;
        SetEvent(g_notify_ev);
        handled = 1;
    }
    ReleaseSRWLockExclusive(&g_sig_lock);
    if (!handled) return FALSE;
    if (!interrupt) Sleep(INFINITE);
    return TRUE;
}

/* Shared with runtime/pion_rt.c and std/proc so handler registration cannot
 * slip above std/proc's temporary CTRL_C_EVENT guard while IgnoreCtrlC is
 * cleared for ConPTY child creation. on_console_ctrl never acquires it. */
extern void pion_win_spawn_lock(void);
extern void pion_win_spawn_unlock(void);

/* Test-only arm/event fired right before ctrl_once takes pion_win_spawn_lock. */
static volatile LONG g_test_ctrl_at_lock_armed = 0;
static HANDLE g_test_ctrl_at_lock = NULL;

static BOOL CALLBACK ctrl_once(PINIT_ONCE once, PVOID param, PVOID *ctx) {
    (void)once; (void)param; (void)ctx;
    if (g_test_ctrl_at_lock_armed &&
        InterlockedCompareExchange(&g_test_ctrl_at_lock_armed, 0, 1) == 1 &&
        g_test_ctrl_at_lock) {
        SetEvent(g_test_ctrl_at_lock);
    }
    pion_win_spawn_lock();
    BOOL ok = SetConsoleCtrlHandler(on_console_ctrl, TRUE);
    DWORD err = ok ? 0 : GetLastError();
    pion_win_spawn_unlock();
    if (!ok) {
        g_ctrl_err = err;
        return FALSE;
    }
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
    if (!InitOnceExecuteOnce(&g_ctrl_once, ctrl_once, NULL, NULL)) {
        g_term_err = g_ctrl_err;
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

/* The termination event (manual-reset, set once a console event was
 * recorded) and the signal_notify event (manual-reset, set while signals are
 * queued), each 0 until install_terminate_handler / signal_notify created it
 * and stable from then on. Not part of the Pion API: std/proc's
 * child_wait_event (std/proc/csrc/proc_win.c) waits on them next to a
 * child, so a change here must keep that use working (pinned by
 * std/os/os_test.pion). */
void pion_os_signal_handles(int64_t out[2]) {
    out[0] = (int64_t)(intptr_t)g_term_ev;
    AcquireSRWLockShared(&g_sig_lock);
    out[1] = (int64_t)(intptr_t)g_notify_ev;
    ReleaseSRWLockShared(&g_sig_lock);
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

/* Windows has no SIGUSR1 / SIGUSR2 / SIGWINCH: the Pion side falls back to
 * the Linux numbers, which signal_notify rejects. */
int32_t pion_os_signum(int32_t which) {
    (void)which;
    return 0;
}

static int check_notify_sig(const char *api, int32_t sig, char *err_buf, int32_t err_cap) {
    if (sig == 2 || sig == 15) return 1;
    char msg[128];
    snprintf(msg, sizeof(msg), "%s: signal %d is not available on Windows (only SIGINT and SIGTERM)", api, (int)sig);
    set_err_k(err_buf, err_cap, PION_IOERR_UNSUPPORTED, 0, msg);
    return 0;
}

int32_t pion_os_signal_notify(int32_t sig, char *err_buf, int32_t err_cap) {
    if (!check_notify_sig("signal_notify", sig, err_buf, err_cap)) return -1;
    AcquireSRWLockExclusive(&g_sig_lock);
    if (!g_notify_ev) {
        g_notify_ev = CreateEventW(NULL, TRUE, FALSE, NULL);
        if (!g_notify_ev) {
            DWORD e = GetLastError();
            ReleaseSRWLockExclusive(&g_sig_lock);
            set_win_err(err_buf, err_cap, "CreateEventW failed", e);
            return -1;
        }
    }
    ReleaseSRWLockExclusive(&g_sig_lock);
    if (!InitOnceExecuteOnce(&g_ctrl_once, ctrl_once, NULL, NULL)) {
        set_win_err(err_buf, err_cap, "SetConsoleCtrlHandler failed", g_ctrl_err);
        return -1;
    }
    AcquireSRWLockExclusive(&g_sig_lock);
    if (sig == 2) g_notify_int = 1;
    else g_notify_term = 1;
    ReleaseSRWLockExclusive(&g_sig_lock);
    return 0;
}

int32_t pion_os_signal_reset(int32_t sig, char *err_buf, int32_t err_cap) {
    if (!check_notify_sig("signal_reset", sig, err_buf, err_cap)) return -1;
    AcquireSRWLockExclusive(&g_sig_lock);
    if (sig == 2) g_notify_int = 0;
    else g_notify_term = 0;
    queue_drop(sig);
    ReleaseSRWLockExclusive(&g_sig_lock);
    return 0;
}

/* See the POSIX file (std/proc's child_wait_event uses it). */
void pion_os_signal_take(int32_t sig) {
    AcquireSRWLockExclusive(&g_sig_lock);
    queue_drop(sig);
    ReleaseSRWLockExclusive(&g_sig_lock);
}

int32_t pion_os_signal_wait(int32_t timeout_ms) {
    AcquireSRWLockShared(&g_sig_lock);
    HANDLE ev = g_notify_ev;
    ReleaseSRWLockShared(&g_sig_lock);
    if (!ev) {
        if (timeout_ms > 0) Sleep((DWORD)timeout_ms);
        return 0;
    }
    ULONGLONG deadline = timeout_ms > 0 ? GetTickCount64() + (ULONGLONG)timeout_ms : 0;
    for (;;) {
        AcquireSRWLockExclusive(&g_sig_lock);
        if (g_queue_len > 0) {
            int sig = g_queue[0];
            queue_drop(sig);
            ReleaseSRWLockExclusive(&g_sig_lock);
            return (int32_t)sig;
        }
        ReleaseSRWLockExclusive(&g_sig_lock);
        DWORD wait;
        if (timeout_ms < 0) {
            wait = INFINITE;
        } else if (timeout_ms == 0) {
            return 0;
        } else {
            ULONGLONG now = GetTickCount64();
            if (now >= deadline) return 0;
            wait = (DWORD)(deadline - now);
        }
        if (WaitForSingleObject(ev, wait) != WAIT_OBJECT_0) {
            if (timeout_ms < 0) continue;
        }
    }
}

/* ---- Standard streams ----------------------------------------------------
 * The CRT stream behind io_print* is flushed under its lock first, then the
 * bytes go to the OS handle: a console gets UTF-16 through WriteConsoleW (an
 * incomplete UTF-8 tail is kept per stream for the next write), anything
 * else the raw bytes through WriteFile. */
static uint8_t g_carry[3][4];
static int g_carry_len[3];

/* Length of an incomplete UTF-8 sequence at the end of p[0..len). */
static int64_t utf8_incomplete_tail(const uint8_t *p, int64_t len) {
    int64_t i = len;
    int back = 0;
    while (i > 0 && back < 4) {
        i--;
        back++;
        uint8_t b = p[i];
        if ((b & 0xC0) == 0x80) continue;
        int need = (b >= 0xF0 && b <= 0xF4) ? 4 : (b >= 0xE0 && b <= 0xEF) ? 3 : (b >= 0xC2 && b <= 0xDF) ? 2 : 1;
        return need > back ? back : 0;
    }
    return 0;
}

/* Writes complete UTF-8 `p[0..len)` to a console as UTF-16, 64 KiB of input
 * at a time (cut only between sequences), so memory stays bounded. */
#define CONSOLE_CHUNK 65536
static int write_console_utf8(HANDLE h, const uint8_t *p, int64_t len, DWORD *err) {
    if (len <= 0) return 0;
    WCHAR *wbuf = (WCHAR *)malloc((size_t)CONSOLE_CHUNK * sizeof(WCHAR));
    if (!wbuf) {
        *err = ERROR_NOT_ENOUGH_MEMORY;
        return -1;
    }
    int64_t pos = 0;
    while (pos < len) {
        int64_t n = len - pos;
        if (n > CONSOLE_CHUNK) {
            n = CONSOLE_CHUNK;
            /* Do not split a sequence: back off over continuation bytes. */
            int back = 0;
            while (back < 3 && (p[pos + n] & 0xC0) == 0x80) {
                n--;
                back++;
            }
        }
        /* One UTF-16 unit at most per UTF-8 byte, so wbuf always fits. */
        int wn = MultiByteToWideChar(CP_UTF8, 0, (const char *)p + pos, (int)n, wbuf, CONSOLE_CHUNK);
        if (wn <= 0) {
            *err = GetLastError();
            free(wbuf);
            return -1;
        }
        int off = 0;
        while (off < wn) {
            int k = wn - off;
            if (k > 8192) {
                k = 8192;
                if (wbuf[off + k - 1] >= 0xD800 && wbuf[off + k - 1] <= 0xDBFF) k--;
            }
            DWORD done = 0;
            if (!WriteConsoleW(h, wbuf + off, (DWORD)k, &done, NULL)) {
                *err = GetLastError();
                free(wbuf);
                return -1;
            }
            if (done == 0) {
                *err = ERROR_WRITE_FAULT;
                free(wbuf);
                return -1;
            }
            off += (int)done;
        }
        pos += n;
    }
    free(wbuf);
    return 0;
}

static int write_file_all(HANDLE h, const uint8_t *p, int64_t len, DWORD *err) {
    int64_t off = 0;
    while (off < len) {
        int64_t want = len - off;
        if (want > (1 << 30)) want = 1 << 30;
        DWORD done = 0;
        if (!WriteFile(h, p + off, (DWORD)want, &done, NULL)) {
            *err = GetLastError();
            return -1;
        }
        if (done == 0) {
            *err = ERROR_WRITE_FAULT;
            return -1;
        }
        off += done;
    }
    return 0;
}

int32_t pion_os_stream_write(int32_t stream, const uint8_t *data, int64_t len,
                             char *err_buf, int32_t err_cap) {
    int s = stream == 2 ? 2 : 1;
    FILE *f = s == 2 ? stderr : stdout;
    const char *what = s == 2 ? "write stderr failed" : "write stdout failed";
    _lock_file(f);
    CRT_ERR_CLEAR();
    if (fflush(f) != 0) {
        crt_err(err_buf, err_cap, s == 2 ? "flush stderr failed" : "flush stdout failed", (DWORD)_doserrno, errno);
        _unlock_file(f);
        return -1;
    }
    intptr_t raw = _get_osfhandle(s);
    if (raw == -1 || raw == -2 || raw == 0) {
        _unlock_file(f);
        set_err_k(err_buf, err_cap, PION_IOERR_OTHER, ERROR_INVALID_HANDLE,
                  s == 2 ? "stderr has no OS handle" : "stdout has no OS handle");
        return -1;
    }
    HANDLE h = (HANDLE)raw;
    DWORD mode = 0, e = 0;
    int rc = 0;
    if (GetConsoleMode(h, &mode)) {
        int carry = g_carry_len[s];
        const uint8_t *p = data;
        uint8_t *joined = NULL;
        int64_t n = len;
        if (carry > 0) {
            joined = (uint8_t *)malloc((size_t)(len + carry));
            if (!joined) {
                _unlock_file(f);
                set_err_k(err_buf, err_cap, PION_IOERR_OUT_OF_MEMORY, 0, "out of memory");
                return -1;
            }
            memcpy(joined, g_carry[s], (size_t)carry);
            if (len > 0) memcpy(joined + carry, data, (size_t)len);
            p = joined;
            n = len + carry;
        }
        int64_t tail = utf8_incomplete_tail(p, n);
        rc = write_console_utf8(h, p, n - tail, &e);
        if (rc == 0) {
            if (tail > 0) memcpy(g_carry[s], p + n - tail, (size_t)tail);
            g_carry_len[s] = (int)tail;
        }
        free(joined);
    } else {
        rc = write_file_all(h, data, len, &e);
    }
    _unlock_file(f);
    if (rc != 0) {
        set_win_err(err_buf, err_cap, what, e);
        /* -2: the reading end is gone (closed pipe), -1: anything else. */
        return (e == ERROR_NO_DATA || e == ERROR_BROKEN_PIPE) ? -2 : -1;
    }
    return 0;
}

int32_t pion_os_stdin_read(uint8_t *buf, int32_t max, char *err_buf, int32_t err_cap) {
    if (max <= 0) {
        set_err_k(err_buf, err_cap, PION_IOERR_INVALID_INPUT, 0, "stdin_read: max must be > 0");
        return -1;
    }
    SetLastError(0);
    int64_t n = pion_world_stdin_read(buf, max, 0);
    if (n == 0 && GetLastError() == ERROR_OPERATION_ABORTED) {
        /* A console read that Ctrl+C / Ctrl+Break aborted returns no
         * bytes, like EOF. The control handler runs on another thread
         * and may not have run yet: report the interruption instead of
         * a false end of input, and let the caller look at the signal
         * (wait_terminated / signal_wait with a timeout). */
        set_err_k(err_buf, err_cap, PION_IOERR_INTERRUPTED, ERROR_OPERATION_ABORTED,
                  "stdin_read: interrupted (console read aborted by Ctrl+C / Ctrl+Break)");
        return -1;
    }
    if (n < 0) {
        int e = errno;
        char msg[160];
        snprintf(msg, sizeof(msg), "read stdin failed: %s", strerror(e));
        set_err_k(err_buf, err_cap, pion_ioerr_kind_from_errno(e), e, msg);
        return -1;
    }
    return (int32_t)n;
}

/* Flushes the CRT streams and any incomplete console UTF-8 tail (as U+FFFD),
 * then ends the process (atexit handlers run). */
void pion_os_exit(int32_t code) {
    fflush(stdout);
    fflush(stderr);
    for (int s = 1; s <= 2; s++) {
        if (g_carry_len[s] == 0) continue;
        intptr_t raw = _get_osfhandle(s);
        DWORD done = 0;
        if (raw != -1 && raw != -2 && raw != 0) WriteConsoleW((HANDLE)raw, L"\xFFFD", 1, &done, NULL);
        g_carry_len[s] = 0;
    }
    exit(code);
}

/* ---- User home directory (dynamic shell32/ole32 lookup) ------------------- */

#ifndef LOAD_LIBRARY_SEARCH_SYSTEM32
#define LOAD_LIBRARY_SEARCH_SYSTEM32 0x00000800
#endif
#define PION_KF_FLAG_DONT_VERIFY 0x00004000u

typedef struct {
    uint32_t Data1;
    uint16_t Data2;
    uint16_t Data3;
    uint8_t Data4[8];
} PionKnownFolderGuid;

typedef HRESULT(WINAPI *sh_get_known_folder_path_fn)(const void *rfid, DWORD dwFlags, HANDLE hToken,
                                                     WCHAR **ppszPath);
typedef void(WINAPI *co_task_mem_free_fn)(void *pv);

static INIT_ONCE g_known_folder_once = INIT_ONCE_STATIC_INIT;
static sh_get_known_folder_path_fn g_sh_get_known_folder_path = NULL;
static co_task_mem_free_fn g_co_task_mem_free = NULL;
static DWORD g_known_folder_err = 0;

static BOOL CALLBACK known_folder_init(PINIT_ONCE once, PVOID param, PVOID *ctx) {
    (void)once;
    (void)param;
    (void)ctx;
    HMODULE shell32 = LoadLibraryExW(L"shell32.dll", NULL, LOAD_LIBRARY_SEARCH_SYSTEM32);
    if (!shell32) {
        g_known_folder_err = GetLastError();
        return TRUE;
    }
    HMODULE ole32 = LoadLibraryExW(L"ole32.dll", NULL, LOAD_LIBRARY_SEARCH_SYSTEM32);
    if (!ole32) {
        g_known_folder_err = GetLastError();
        return TRUE;
    }
    FARPROC p_sh = GetProcAddress(shell32, "SHGetKnownFolderPath");
    FARPROC p_free = GetProcAddress(ole32, "CoTaskMemFree");
    if (!p_sh || !p_free) {
        g_known_folder_err = GetLastError();
        return TRUE;
    }
    g_sh_get_known_folder_path = (sh_get_known_folder_path_fn)(void (*)(void))p_sh;
    g_co_task_mem_free = (co_task_mem_free_fn)(void (*)(void))p_free;
    return TRUE;
}

char *pion_os_user_home_dir(char *err_buf, int32_t err_cap) {
    /* FOLDERID_Profile = {5E6C858F-0E22-4760-9AFE-EA3317B67173} */
    static const PionKnownFolderGuid kFolderIdProfile = {
        0x5E6C858Fu, 0x0E22u, 0x4760u, {0x9Au, 0xFEu, 0xEAu, 0x33u, 0x17u, 0xB6u, 0x71u, 0x73u}
    };
    (void)InitOnceExecuteOnce(&g_known_folder_once, known_folder_init, NULL, NULL);
    if (!g_sh_get_known_folder_path || !g_co_task_mem_free) {
        set_err_k(err_buf, err_cap, PION_IOERR_NOT_FOUND, (int64_t)g_known_folder_err,
                  "user_home_dir: SHGetKnownFolderPath unavailable");
        return NULL;
    }
    WCHAR *wpath = NULL;
    HRESULT hr = g_sh_get_known_folder_path(&kFolderIdProfile, PION_KF_FLAG_DONT_VERIFY, NULL, &wpath);
    if (FAILED(hr) || !wpath || wpath[0] == L'\0') {
        if (wpath) g_co_task_mem_free(wpath);
        set_err_k(err_buf, err_cap, PION_IOERR_NOT_FOUND, (int64_t)(uint32_t)hr,
                  "user_home_dir: home directory not found");
        return NULL;
    }
    char *out = wide_to_utf8(wpath);
    g_co_task_mem_free(wpath);
    if (!out) {
        set_err_k(err_buf, err_cap, PION_IOERR_OUT_OF_MEMORY, 0, "out of memory");
        return NULL;
    }
    return out;
}

/* ---- System information --------------------------------------------------- */
int32_t pion_os_name_id(void) {
    return 4;
}

int32_t pion_os_arch_id(void) {
#if defined(_M_X64) || defined(__x86_64__)
    return 0;
#elif defined(_M_ARM64) || defined(__aarch64__)
    return 1;
#else
    return 9;
#endif
}

static char *dup_cstr(const char *s) {
    size_t n = strlen(s) + 1;
    char *out = (char *)malloc(n);
    if (out) memcpy(out, s, n);
    return out;
}

typedef LONG(WINAPI *rtl_get_version_fn)(OSVERSIONINFOW *);

char *pion_os_version(char *err_buf, int32_t err_cap) {
    HMODULE ntdll = GetModuleHandleW(L"ntdll.dll");
    FARPROC proc = ntdll ? GetProcAddress(ntdll, "RtlGetVersion") : NULL;
    if (!proc) {
        set_win_err(err_buf, err_cap, "RtlGetVersion unavailable", GetLastError());
        return NULL;
    }
    rtl_get_version_fn get = (rtl_get_version_fn)(void (*)(void))proc;
    OSVERSIONINFOW vi;
    memset(&vi, 0, sizeof(vi));
    vi.dwOSVersionInfoSize = sizeof(vi);
    if (get(&vi) != 0) {
        set_err(err_buf, err_cap, "RtlGetVersion failed");
        return NULL;
    }
    char buf[64];
    snprintf(buf, sizeof(buf), "%lu.%lu.%lu", (unsigned long)vi.dwMajorVersion,
             (unsigned long)vi.dwMinorVersion, (unsigned long)vi.dwBuildNumber);
    char *out = dup_cstr(buf);
    if (!out) set_err_k(err_buf, err_cap, PION_IOERR_OUT_OF_MEMORY, 0, "out of memory");
    return out;
}

char *pion_os_hostname(char *err_buf, int32_t err_cap) {
    DWORD size = 0;
    (void)GetComputerNameExW(ComputerNameDnsHostname, NULL, &size);
    if (size == 0) size = 256;
    WCHAR *w = (WCHAR *)malloc((size_t)(size + 1) * sizeof(WCHAR));
    if (!w) {
        set_err_k(err_buf, err_cap, PION_IOERR_OUT_OF_MEMORY, 0, "out of memory");
        return NULL;
    }
    if (!GetComputerNameExW(ComputerNameDnsHostname, w, &size)) {
        DWORD e = GetLastError();
        free(w);
        set_win_err(err_buf, err_cap, "GetComputerNameExW failed", e);
        return NULL;
    }
    w[size] = L'\0';
    char *out = wide_to_utf8(w);
    free(w);
    if (!out) set_err(err_buf, err_cap, "host name is not convertible to UTF-8");
    return out;
}

int32_t pion_os_cpu_count(void) {
    DWORD_PTR pm = 0, sm = 0;
    if (GetActiveProcessorGroupCount() <= 1 && GetProcessAffinityMask(GetCurrentProcess(), &pm, &sm) && pm != 0) {
        int n = 0;
        while (pm) {
            pm &= pm - 1;
            n++;
        }
        return n;
    }
    DWORD all = GetActiveProcessorCount(ALL_PROCESSOR_GROUPS);
    return all > 0 ? (int32_t)all : 1;
}

/* Seconds between 1601-01-01 (FILETIME epoch) and 1970-01-01. */
#define EPOCH_DIFF_SECS 11644473600LL

/* Latest accepted instant: 30827-12-30T00:00:00Z, so the local time of any
 * zone (at most +14 h) still fits SYSTEMTIME (years 1601 .. 30827). */
#define UTC_OFFSET_MAX_SECS (910692730085LL - 2LL * 86400LL)

/* Exactly one of `dtz` (the system zone, dynamic DST rules) and `tz` (a
 * fixed zone, test hook) is non-NULL. */
static int32_t utc_offset_in(const DYNAMIC_TIME_ZONE_INFORMATION *dtz, const TIME_ZONE_INFORMATION *tz,
                             int64_t secs, int32_t *off_out, char *err_buf, int32_t err_cap) {
    if (secs < -EPOCH_DIFF_SECS || secs > UTC_OFFSET_MAX_SECS) {
        set_err_k(err_buf, err_cap, PION_IOERR_INVALID_INPUT, 0, "utc_offset: time out of range");
        return -1;
    }
    ULONGLONG ticks = (ULONGLONG)(secs + EPOCH_DIFF_SECS) * 10000000ULL;
    FILETIME ft;
    ft.dwLowDateTime = (DWORD)ticks;
    ft.dwHighDateTime = (DWORD)(ticks >> 32);
    SYSTEMTIME utc, loc;
    if (!FileTimeToSystemTime(&ft, &utc)) {
        set_win_err(err_buf, err_cap, "FileTimeToSystemTime failed", GetLastError());
        return -1;
    }
    BOOL ok = dtz ? SystemTimeToTzSpecificLocalTimeEx(dtz, &utc, &loc)
                  : SystemTimeToTzSpecificLocalTime(tz, &utc, &loc);
    if (!ok) {
        set_win_err(err_buf, err_cap, "SystemTimeToTzSpecificLocalTime(Ex) failed", GetLastError());
        return -1;
    }
    FILETIME lft;
    if (!SystemTimeToFileTime(&loc, &lft)) {
        set_win_err(err_buf, err_cap, "SystemTimeToFileTime failed", GetLastError());
        return -1;
    }
    ULONGLONG lt = ((ULONGLONG)lft.dwHighDateTime << 32) | lft.dwLowDateTime;
    /* Unsigned difference first: both values can exceed INT64_MAX / 2. */
    ULONGLONG mag = lt >= ticks ? lt - ticks : ticks - lt;
    ULONGLONG secs_off = mag / 10000000ULL;
    if (secs_off > 7LL * 86400LL) { /* no real zone is a week away */
        set_err(err_buf, err_cap, "utc_offset: implausible offset");
        return -1;
    }
    *off_out = lt >= ticks ? (int32_t)secs_off : -(int32_t)secs_off;
    return 0;
}

int32_t pion_os_utc_offset(int64_t secs, int32_t *off_out, char *err_buf, int32_t err_cap) {
    DYNAMIC_TIME_ZONE_INFORMATION tz;
    if (GetDynamicTimeZoneInformation(&tz) == TIME_ZONE_ID_INVALID) {
        set_win_err(err_buf, err_cap, "GetDynamicTimeZoneInformation failed", GetLastError());
        return -1;
    }
    return utc_offset_in(&tz, NULL, secs, off_out, err_buf, err_cap);
}

/* ---- process memory, thread CPU time, C allocator ---------------------- */

/* out[0] WorkingSetSize, out[1] PrivateUsage (commit charge), out[2]
 * PeakWorkingSetSize. */
int32_t pion_os_process_memory(int64_t *out, char *err_buf, int32_t err_cap) {
    PROCESS_MEMORY_COUNTERS_EX pmc;
    memset(&pmc, 0, sizeof(pmc));
    pmc.cb = sizeof(pmc);
    if (!K32GetProcessMemoryInfo(GetCurrentProcess(), (PROCESS_MEMORY_COUNTERS *)&pmc, sizeof(pmc))) {
        set_win_err(err_buf, err_cap, "GetProcessMemoryInfo failed", GetLastError());
        return -1;
    }
    out[0] = (int64_t)pmc.WorkingSetSize;
    out[1] = (int64_t)pmc.PrivateUsage;
    out[2] = (int64_t)pmc.PeakWorkingSetSize;
    return 0;
}

/* Linux / Android only (os.pion never calls it here). */
char *pion_os_proc_self_status(int64_t *len_out, char *err_buf, int32_t err_cap) {
    (void)len_out;
    set_err_k(err_buf, err_cap, PION_IOERR_UNSUPPORTED, 0, "/proc/self/status: Linux / Android only");
    return NULL;
}

/* CPU time (kernel + user) of the calling thread in ns (100 ns ticks). */
int32_t pion_os_thread_cpu_ns(int64_t *out, char *err_buf, int32_t err_cap) {
    FILETIME ct, et, kt, ut;
    if (!GetThreadTimes(GetCurrentThread(), &ct, &et, &kt, &ut)) {
        set_win_err(err_buf, err_cap, "GetThreadTimes failed", GetLastError());
        return -1;
    }
    uint64_t k = ((uint64_t)kt.dwHighDateTime << 32) | kt.dwLowDateTime;
    uint64_t u = ((uint64_t)ut.dwHighDateTime << 32) | ut.dwLowDateTime;
    *out = (int64_t)(k + u) * 100LL;
    return 0;
}

/* glibc only: nothing to tune or trim here. */
int32_t pion_os_tune_c_allocator(int32_t arena_max, int32_t mmap_threshold, int32_t trim_threshold) {
    (void)arena_max;
    (void)mmap_threshold;
    (void)trim_threshold;
    return 0;
}

int32_t pion_os_trim_c_allocator(void) {
    return 0;
}

/* Test hook: 1 when built against glibc on Linux. */
int32_t pion_os_test_is_glibc(void) {
    return 0;
}

/* Test hook: utc_offset in a fixed zone of `bias_minutes` (Windows sign:
 * UTC = local + bias, so UTC+8 is -480) with no daylight saving. */
int32_t pion_os_test_utc_offset_fixed(int64_t secs, int32_t bias_minutes, int32_t *off_out,
                                      char *err_buf, int32_t err_cap) {
    TIME_ZONE_INFORMATION tz;
    memset(&tz, 0, sizeof(tz)); /* StandardDate.wMonth == 0: no daylight saving */
    tz.Bias = bias_minutes;
    return utc_offset_in(NULL, &tz, secs, off_out, err_buf, err_cap);
}

/* Test hook: `len >= 0` makes fd 0 a pipe holding `data` then EOF (saving the
 * real stdin, `len` <= 4096); `len < 0` puts the real stdin back. */
static int g_saved_stdin = -1;

int32_t pion_os_test_stdin_bytes(const uint8_t *data, int32_t len) {
    if (len >= 0) {
        int fds[2];
        if (len > 4096 || _pipe(fds, 8192, _O_BINARY) != 0) return -1;
        if (g_saved_stdin < 0) g_saved_stdin = _dup(0);
        if (g_saved_stdin < 0 || _write(fds[1], data, (unsigned)len) != len || _dup2(fds[0], 0) != 0) return -1;
        _close(fds[0]);
        _close(fds[1]);
    } else {
        if (g_saved_stdin < 0 || _dup2(g_saved_stdin, 0) != 0) return -1;
        _close(g_saved_stdin);
        g_saved_stdin = -1;
    }
    return 0;
}

int32_t pion_os_test_mkdir(const char *path, int32_t mode) {
    (void)mode;
    return CreateDirectoryA(path, NULL) ? 0 : -1;
}

int32_t pion_os_test_chmod(const char *path, int32_t mode) {
    (void)path;
    (void)mode;
    return -1;
}

int32_t pion_os_test_rmdir(const char *path) {
    return RemoveDirectoryA(path) ? 0 : -1;
}

/* Windows: no POSIX modes to deny a directory with; the PermissionDenied and
 * deleted-cwd cases are POSIX only. */
/* Test hook: one greppable stderr line (kept in CI logs) for a skipped case. */
int32_t pion_os_test_note(const char *line) {
    fprintf(stderr, "%s\n", line);
    fflush(stderr);
    return 0;
}

int32_t pion_os_test_perms_apply(void) {
    return 0;
}

/* Test hook (not part of the Pion API): run the registered handler routine
 * as Windows would for Ctrl+Break (whatever `sig` is). (A real Ctrl+Break to
 * the caller's console lives in the std/os e2e app, csrc/group_win.c,
 * behind a private-console check.) */
int32_t pion_os_test_signal_self(int32_t sig) {
    (void)sig;
    if (!g_term_ev && !g_notify_ev) return -1;
    on_console_ctrl(CTRL_BREAK_EVENT);
    return 0;
}

/* Test hook: `on != 0` points CRT fd 1 at an anonymous pipe whose read end
 * is already closed (saving the real stdout); `on == 0` restores it. */
static int g_saved_stdout = -1;

int32_t pion_os_test_stdout_closed_pipe(int32_t on) {
    fflush(stdout);
    if (on) {
        HANDLE r = NULL, w = NULL;
        if (g_saved_stdout >= 0 || !CreatePipe(&r, &w, NULL, 0)) return -1;
        int fd = _open_osfhandle((intptr_t)w, _O_BINARY);
        if (fd < 0) {
            CloseHandle(r);
            CloseHandle(w);
            return -1;
        }
        g_saved_stdout = _dup(1);
        int rc = (g_saved_stdout >= 0 && _dup2(fd, 1) == 0) ? 0 : -1;
        _close(fd);
        CloseHandle(r);
        return rc;
    }
    if (g_saved_stdout < 0 || _dup2(g_saved_stdout, 1) != 0) return -1;
    _close(g_saved_stdout);
    g_saved_stdout = -1;
    return 0;
}

/* Test hook: Windows raises no SIGPIPE, and has nothing to turn off. */
int32_t pion_os_test_stdout_nosigpipe(void) {
    return 0;
}

/* Test hooks (not part of the Pion API): signal when ctrl_once is about to
 * acquire pion_win_spawn_lock so std/proc/e2e can test lock serialization
 * deterministically without sleeps. */
int32_t pion_os_test_ctrl_lock_arm(void) {
    if (!g_test_ctrl_at_lock) {
        g_test_ctrl_at_lock = CreateEventW(NULL, TRUE, FALSE, NULL);
        if (!g_test_ctrl_at_lock) return -1;
    } else {
        ResetEvent(g_test_ctrl_at_lock);
    }
    InterlockedExchange(&g_test_ctrl_at_lock_armed, 1);
    return 0;
}

int32_t pion_os_test_ctrl_lock_wait(int32_t timeout_ms) {
    if (!g_test_ctrl_at_lock) return -1;
    DWORD wr = WaitForSingleObject(g_test_ctrl_at_lock, timeout_ms < 0 ? INFINITE : (DWORD)timeout_ms);
    if (wr == WAIT_OBJECT_0) return 1;
    if (wr == WAIT_TIMEOUT) return 0;
    return -1;
}

int32_t pion_os_test_ctrl_lock_cleanup(void) {
    InterlockedExchange(&g_test_ctrl_at_lock_armed, 0);
    if (g_test_ctrl_at_lock) {
        CloseHandle(g_test_ctrl_at_lock);
        g_test_ctrl_at_lock = NULL;
    }
    return 0;
}

/* ---- environ ------------------------------------------------------------ */

/* Every environment entry as UTF-8 `name=value` + NUL in one malloc'd block
 * of *len_out bytes (the caller frees it): GetEnvironmentStringsW without the
 * entries that are not valid UTF-16; NULL when out of memory. Entries with an
 * empty name (the hidden per-drive `=C:=C:\...`) are left in: parse_environ
 * (os.pion) skips them on every platform. */
char *pion_os_environ(int64_t *len_out) {
    *len_out = 0;
    LPWCH block = GetEnvironmentStringsW();
    if (!block) {
        char *empty = (char *)malloc(1);
        return empty;
    }
    size_t cap = 4096, off = 0;
    char *out = (char *)malloc(cap);
    if (!out) {
        FreeEnvironmentStringsW(block);
        return NULL;
    }
    for (LPWCH e = block; *e; e += wcslen(e) + 1) {
        /* Hidden `=C:=C:\` entries pass through: parse_environ (os.pion) skips
         * every entry with an empty name, the same rule on every platform. */
        int n = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, e, -1, NULL, 0, NULL, NULL);
        if (n <= 0) continue; /* not valid UTF-16: env_get gives None for it too */
        if (off + (size_t)n > cap) {
            while (off + (size_t)n > cap) cap *= 2;
            char *grown = (char *)realloc(out, cap);
            if (!grown) {
                free(out);
                FreeEnvironmentStringsW(block);
                return NULL;
            }
            out = grown;
        }
        if (WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, e, -1, out + off, n, NULL, NULL) != n) continue;
        off += (size_t)n;
    }
    FreeEnvironmentStringsW(block);
    *len_out = (int64_t)off;
    return out;
}

#endif
