/* std/proc C glue. `pion_proc_communicate` (shared contract, see its comment
 * in proc_posix.c): pion_proc_communicate(h, in, in_len, timeout_ms,
 * max_bytes, slots, err_buf, err_cap) returns 1 done, 0 timeout (output so
 * far returned), -2 an output stream over `max_bytes` (output so far returned,
 * `err_buf` = std/ioerr FileTooLarge record), -1 error (an ioerr record, no
 * output; -1 and -2 are told apart by the return code, not the record); it closes
 * the child's stdin and neither signals nor reaps the child, except with
 * kill_group_on_reap: then, once the child exits during the call, what is
 * left of its group is killed and the child reaped (record_exit), and the call goes
 * on reading the outputs to EOF or the deadline. */
#ifdef _WIN32

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#include <tlhelp32.h>

#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>

#include "pion_ioerr.h"

#ifndef PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE
#define PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE 0x00020016
#endif
#ifndef PROC_THREAD_ATTRIBUTE_JOB_LIST
#define PROC_THREAD_ATTRIBUTE_JOB_LIST 0x0002000D
#endif

#define PION_CONSOLE_IGNORE_CTRL_C 0x1u

typedef void *PionHPCON;
typedef HRESULT (WINAPI *PionCreatePseudoConsoleFn)(COORD, HANDLE, HANDLE, DWORD, PionHPCON *);
typedef HRESULT (WINAPI *PionResizePseudoConsoleFn)(PionHPCON, COORD);
typedef void (WINAPI *PionClosePseudoConsoleFn)(PionHPCON);
typedef LONG (WINAPI *PionNtQueryInformationProcessFn)(
    HANDLE ProcessHandle,
    ULONG ProcessInformationClass,
    PVOID ProcessInformation,
    ULONG ProcessInformationLength,
    PULONG ReturnLength);

typedef struct {
    PVOID reserved1;
    PVOID peb_base_address;
    PVOID reserved2[2];
    ULONG_PTR unique_process_id;
    PVOID reserved3;
} PionProcessBasicInfo;

#define PION_PROC_MAX_SLOTS 1024

typedef struct {
    CRITICAL_SECTION cs;
    LONG refcnt;
    HANDLE close_evt, stdin_close_evt;
    int closed, stdin_closed;
    unsigned readers, writers;
    DWORD pid;
    HANDLE h_proc;
    HANDLE h_job;
    HANDLE h_stdin; /* always the overlapped end of a named pipe */
    HANDLE h_stdout;
    HANDLE h_stderr;
    PionHPCON h_pty;
    int is_pty;
    int new_group; /* CREATE_NEW_PROCESS_GROUP: Ctrl+Break can target it */
    int term_reported; /* child_wait_event returned the termination signal */
    int reaped;
    int exit_kind;
    int exit_code;
    int kill_group_on_reap; /* SpawnOptions.kill_group_on_reap */
    int keep_tree_on_close; /* SpawnOptions.keep_tree_on_close */
    int job_bind_mode;      /* PION_JOB_BIND_* */
} PionProc;

typedef struct {
    uint32_t gen;
    PionProc *proc;
} PionProcSlot;

static INIT_ONCE g_init_once = INIT_ONCE_STATIC_INIT;
static CRITICAL_SECTION g_table_cs;
static PionProcSlot g_slots[PION_PROC_MAX_SLOTS];
static volatile LONG g_pipe_seq = 0;

/* Shared with runtime/pion_rt.c's built-in pion_world_exec* spawns so
 * temporary IgnoreCtrlC clearing for ConPTY never leaks into concurrent
 * non-PTY children launched via proc_exec* or concurrent control-handler
 * registrations. */
extern void pion_win_spawn_lock(void);
extern void pion_win_spawn_unlock(void);

/* Test-only pause hook state (non-Pion API, zero overhead when unarmed). */
static volatile LONG g_test_ctrlc_arm = 0;
static HANDLE g_test_ctrlc_entered = NULL;
static HANDLE g_test_ctrlc_release = NULL;
static HANDLE g_test_ctrlc_guard_hit = NULL;
static volatile LONG g_test_ctrlc_guard_armed = 0;
static volatile LONG g_test_ctrlc_wait_ok = 0;
static volatile LONG g_private_console_ok = 0;

static PionCreatePseudoConsoleFn g_create_conpty = NULL;
static PionResizePseudoConsoleFn g_resize_conpty = NULL;
static PionClosePseudoConsoleFn g_close_conpty = NULL;
static PionNtQueryInformationProcessFn g_nt_query_info_process = NULL;

static BOOL CALLBACK pion_proc_win_init(PINIT_ONCE once, PVOID param, PVOID *ctx) {
    (void)once; (void)param; (void)ctx;
    InitializeCriticalSection(&g_table_cs);
    HMODULE k32 = GetModuleHandleW(L"kernel32.dll");
    if (k32) {
        g_create_conpty = (PionCreatePseudoConsoleFn)(void *)GetProcAddress(k32, "CreatePseudoConsole");
        g_resize_conpty = (PionResizePseudoConsoleFn)(void *)GetProcAddress(k32, "ResizePseudoConsole");
        g_close_conpty = (PionClosePseudoConsoleFn)(void *)GetProcAddress(k32, "ClosePseudoConsole");
    }
    HMODULE ntdll = GetModuleHandleW(L"ntdll.dll");
    if (ntdll) {
        g_nt_query_info_process = (PionNtQueryInformationProcessFn)(void *)GetProcAddress(ntdll, "NtQueryInformationProcess");
    }
    return TRUE;
}

static void ensure_init(void) {
    InitOnceExecuteOnce(&g_init_once, pion_proc_win_init, NULL, NULL);
}

/* Read-only probe of RTL_USER_PROCESS_PARAMETERS.ConsoleFlags bit 0
 * (CONSOLE_IGNORE_CTRL_C = 0x1) via NtQueryInformationProcess, compatible with
 * MinGW and MSVC on x86_64 and ARM64 (and 32-bit x86) without relying on
 * header-specific winternl.h fields. Never writes to the PEB. */
static int win_current_ignores_ctrl_c(void) {
    if (!g_nt_query_info_process) return 0;
    if (sizeof(void *) != 4 && sizeof(void *) != 8) return 0;
    PionProcessBasicInfo pbi;
    memset(&pbi, 0, sizeof(pbi));
    ULONG ret_len = 0;
    /* ProcessBasicInformation = 0 */
    LONG status = g_nt_query_info_process(
        GetCurrentProcess(), 0, &pbi, (ULONG)sizeof(pbi), &ret_len);
    if (status < 0 || !pbi.peb_base_address) return 0;

    const size_t params_off = (sizeof(void *) == 8) ? 0x20u : 0x10u;
    const size_t cflags_off = (sizeof(void *) == 8) ? 0x18u : 0x14u;
    const unsigned char *peb = (const unsigned char *)pbi.peb_base_address;
    const unsigned char *params = NULL;
    memcpy(&params, peb + params_off, sizeof(params));
    if (!params) return 0;

    ULONG console_flags = 0;
    memcpy(&console_flags, params + cflags_off, sizeof(console_flags));
    return (console_flags & PION_CONSOLE_IGNORE_CTRL_C) != 0 ? 1 : 0;
}

/* Temporary CTRL_C_EVENT guard held only while IgnoreCtrlC is cleared for
 * ConPTY child creation so a console Ctrl+C during CreateProcessW (or after a
 * failed restore) cannot terminate the parent process. Handler routines are
 * not inherited across CreateProcessW. */
static BOOL WINAPI win_ignore_ctrlc_guard(DWORD ctrl_type) {
    if (ctrl_type != CTRL_C_EVENT) return FALSE;
    if (g_test_ctrlc_guard_armed &&
        InterlockedCompareExchange(&g_test_ctrlc_guard_armed, 1, 1) == 1 &&
        g_test_ctrlc_guard_hit) {
        SetEvent(g_test_ctrlc_guard_hit);
    }
    return TRUE;
}

/* Serializes CreateProcessW with runtime/pion_rt.c's built-in
 * pion_world_exec* spawns via pion_win_spawn_lock/unlock so concurrent
 * non-PTY spawns never observe a temporarily cleared IgnoreCtrlC bit.
 * Uses only SetConsoleCtrlHandler; never writes to the PEB directly. */
static BOOL win_call_create_process(
    LPCWSTR app_name, LPWSTR cmd_line, BOOL b_inherit, DWORD cflags,
    LPVOID env_block, LPCWSTR wcwd, LPSTARTUPINFOW si,
    PROCESS_INFORMATION *pi, int reset_ctrl_c) {
    ensure_init();
    pion_win_spawn_lock();
    int guard_installed = 0;
    int cleared = 0;
    if (reset_ctrl_c && win_current_ignores_ctrl_c()) {
        guard_installed = SetConsoleCtrlHandler(win_ignore_ctrlc_guard, TRUE) ? 1 : 0;
        if (guard_installed) {
            cleared = SetConsoleCtrlHandler(NULL, FALSE) ? 1 : 0;
        }
    }
    if (cleared && g_test_ctrlc_arm && InterlockedCompareExchange(&g_test_ctrlc_arm, 0, 1) == 1) {
        if (g_test_ctrlc_entered) SetEvent(g_test_ctrlc_entered);
        if (g_test_ctrlc_release) {
            DWORD wr = WaitForSingleObject(g_test_ctrlc_release, 5000);
            InterlockedExchange(&g_test_ctrlc_wait_ok, wr == WAIT_OBJECT_0 ? 1 : 0);
        }
    }
    BOOL ok = CreateProcessW(
        app_name, cmd_line, NULL, NULL, b_inherit, cflags,
        env_block, wcwd, si, pi);
    DWORD ce = ok ? 0 : GetLastError();
    BOOL restored = FALSE;
    if (cleared) {
        restored = SetConsoleCtrlHandler(NULL, TRUE);
    }
    if (guard_installed && (!cleared || restored)) {
        (void)SetConsoleCtrlHandler(win_ignore_ctrlc_guard, FALSE);
    }
    pion_win_spawn_unlock();
    if (!ok) SetLastError(ce);
    return ok;
}

/* Every fallible call fills `err_buf`, an std/ioerr error record
 * (`pion_ioerr.h`): the `ErrorKind`, the raw `GetLastError()` (0 when the
 * error did not come from the OS) and a UTF-8 message. */
static void set_err(char *buf, int32_t cap, int32_t kind, const char *msg) {
    pion_ioerr_set(buf, cap, kind, 0, msg);
}

static void set_errf(char *buf, int32_t cap, int32_t kind, int64_t code, const char *fmt, ...) {
    char *m = pion_ioerr_tag(buf, cap, kind, code);
    if (!m) return;
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(m, (size_t)(cap - PION_IOERR_HDR), fmt, ap);
    va_end(ap);
}

#define OOM PION_IOERR_OUT_OF_MEMORY
#define BADARG PION_IOERR_INVALID_INPUT

/* `<ctx> (winerr=N): <system text>` of kind `kind`. */
static void set_win_err_kind(char *buf, int32_t cap, int32_t kind, const char *ctx, DWORD err) {
    WCHAR wmsg[256];
    DWORD n = FormatMessageW(
        FORMAT_MESSAGE_FROM_SYSTEM | FORMAT_MESSAGE_IGNORE_INSERTS,
        NULL, err, 0, wmsg, (DWORD)(sizeof(wmsg) / sizeof(wmsg[0])), NULL);
    while (n > 0 && (wmsg[n - 1] == L'\r' || wmsg[n - 1] == L'\n' || wmsg[n - 1] == L' ')) {
        wmsg[--n] = L'\0';
    }
    char umsg[512];
    if (n > 0 && WideCharToMultiByte(CP_UTF8, 0, wmsg, -1, umsg, (int)sizeof(umsg), NULL, NULL) > 0) {
        set_errf(buf, cap, kind, (int64_t)err, "%s (winerr=%lu): %s", ctx, (unsigned long)err, umsg);
    } else {
        set_errf(buf, cap, kind, (int64_t)err, "%s (winerr=%lu)", ctx, (unsigned long)err);
    }
}

/* As above, the kind mapped from `err`. */
static void set_win_err(char *buf, int32_t cap, const char *ctx, DWORD err) {
    set_win_err_kind(buf, cap, pion_ioerr_kind_from_win32(err), ctx, err);
}

static WCHAR *utf8_to_wide(const char *s) {
    if (!s) s = "";
    int needed = MultiByteToWideChar(CP_UTF8, 0, s, -1, NULL, 0);
    if (needed <= 0) return NULL;
    WCHAR *w = (WCHAR *)malloc((size_t)needed * sizeof(WCHAR));
    if (!w) return NULL;
    if (MultiByteToWideChar(CP_UTF8, 0, s, -1, w, needed) <= 0) {
        free(w);
        return NULL;
    }
    return w;
}

/* Strict UTF-8 -> UTF-16 (NULL on invalid UTF-8 or OOM), for paths. */
static WCHAR *utf8_to_wide_strict(const char *s) {
    if (!s) return NULL;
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

/* `cwd` ("" = inherit) as UTF-16 through the strict conversion. 0 with
 * err_buf set when it is not valid UTF-8. */
static int cwd_to_wide(const char *cwd, WCHAR **out, char *err_buf, int32_t err_cap) {
    *out = NULL;
    if (!cwd || cwd[0] == '\0') return 1;
    *out = utf8_to_wide_strict(cwd);
    if (!*out) {
        set_err(err_buf, err_cap, BADARG, "cwd is not valid UTF-8");
        return 0;
    }
    return 1;
}

static int64_t slot_register(PionProc *p) {
    ensure_init();
    p->close_evt = CreateEventW(NULL, TRUE, FALSE, NULL);
    if (!p->close_evt) return 0;
    p->stdin_close_evt = CreateEventW(NULL, TRUE, FALSE, NULL);
    if (!p->stdin_close_evt) {
        CloseHandle(p->close_evt);
        return 0;
    }
    EnterCriticalSection(&g_table_cs);
    for (uint32_t i = 0; i < PION_PROC_MAX_SLOTS; i++) {
        if (g_slots[i].proc == NULL) {
            g_slots[i].gen++;
            if (g_slots[i].gen == 0) g_slots[i].gen = 1;
            g_slots[i].proc = p;
            uint64_t handle = ((uint64_t)g_slots[i].gen << 16) | (uint64_t)(i + 1u);
            LeaveCriticalSection(&g_table_cs);
            return (int64_t)handle;
        }
    }
    LeaveCriticalSection(&g_table_cs);
    CloseHandle(p->close_evt);
    CloseHandle(p->stdin_close_evt);
    return 0;
}

static PionProc *slot_acquire(int64_t h) {
    ensure_init();
    uint64_t raw = (uint64_t)h;
    if (raw == 0) return NULL;
    uint32_t idx1 = (uint32_t)(raw & 0xFFFFu);
    uint32_t gen = (uint32_t)((uint64_t)raw >> 16);
    if (idx1 == 0 || idx1 > PION_PROC_MAX_SLOTS) return NULL;
    uint32_t idx = idx1 - 1u;

    EnterCriticalSection(&g_table_cs);
    PionProc *p = NULL;
    if (g_slots[idx].proc != NULL && g_slots[idx].gen == gen) {
        p = g_slots[idx].proc;
        InterlockedIncrement(&p->refcnt);
    }
    LeaveCriticalSection(&g_table_cs);
    return p;
}

/* The slot owns one reference. Process, job, console and cancellation
 * events survive until every waiter, signaler and stream user has left.
 * Host pipes are already closed before ClosePseudoConsole can flush. */
static void destroy_child(PionProc *p) {
    HANDLE h_job = p->h_job;
    int keep_tree = p->keep_tree_on_close;
    /* keep_tree_on_close: the job lets its processes live past this handle
     * (POSIX `child_close` never signals the group either): its limits are
     * read, the kill-on-close bit alone taken off, and written back. When
     * that fails, closing the handle would end the very tree the caller asked
     * to keep: the handle is left open (the job then ends with this process,
     * as it would have without the option). */
    int keep_job_open = 0;
    if (h_job && keep_tree) {
        JOBOBJECT_EXTENDED_LIMIT_INFORMATION info;
        memset(&info, 0, sizeof(info));
        if (QueryInformationJobObject(h_job, JobObjectExtendedLimitInformation, &info, sizeof(info), NULL)) {
            info.BasicLimitInformation.LimitFlags &= ~(DWORD)JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
            if (!SetInformationJobObject(h_job, JobObjectExtendedLimitInformation, &info, sizeof(info)))
                keep_job_open = 1;
        } else {
            keep_job_open = 1;
        }
    }

    if (p->h_pty && g_close_conpty) g_close_conpty(p->h_pty);
    if (h_job && !keep_job_open) CloseHandle(h_job);
    CloseHandle(p->h_proc);
    CloseHandle(p->close_evt);
    CloseHandle(p->stdin_close_evt);
}

static void proc_release(PionProc *p) {
    if (!p) return;
    if (InterlockedDecrement(&p->refcnt) == 0) {
        destroy_child(p);
        DeleteCriticalSection(&p->cs);
        free(p);
    }
}

typedef struct {
    WCHAR *data;
    size_t len;
    size_t cap;
} WBuf;

static int wbuf_push(WBuf *b, WCHAR c) {
    if (b->len + 1 >= b->cap) {
        size_t ncap = b->cap ? b->cap * 2 : 128;
        WCHAR *nd = (WCHAR *)realloc(b->data, ncap * sizeof(WCHAR));
        if (!nd) return 0;
        b->data = nd;
        b->cap = ncap;
    }
    b->data[b->len++] = c;
    b->data[b->len] = L'\0';
    return 1;
}

static int wbuf_push_str(WBuf *b, const WCHAR *s) {
    for (size_t i = 0; s[i] != L'\0'; i++) {
        if (!wbuf_push(b, s[i])) return 0;
    }
    return 1;
}

/* Standard Win32 CommandLineToArgvW quoting */
static int append_win32_arg(WBuf *b, const WCHAR *arg) {
    int need_quote = (arg[0] == L'\0');
    for (size_t i = 0; arg[i] != L'\0'; i++) {
        if (arg[i] == L' ' || arg[i] == L'\t' || arg[i] == L'"') {
            need_quote = 1;
            break;
        }
    }
    if (!need_quote) return wbuf_push_str(b, arg);
    if (!wbuf_push(b, L'"')) return 0;
    size_t bs = 0;
    for (size_t i = 0; arg[i] != L'\0'; i++) {
        if (arg[i] == L'\\') {
            bs++;
        } else if (arg[i] == L'"') {
            for (size_t j = 0; j < bs * 2 + 1; j++) {
                if (!wbuf_push(b, L'\\')) return 0;
            }
            if (!wbuf_push(b, L'"')) return 0;
            bs = 0;
        } else {
            for (size_t j = 0; j < bs; j++) {
                if (!wbuf_push(b, L'\\')) return 0;
            }
            bs = 0;
            if (!wbuf_push(b, arg[i])) return 0;
        }
    }
    for (size_t j = 0; j < bs * 2; j++) {
        if (!wbuf_push(b, L'\\')) return 0;
    }
    return wbuf_push(b, L'"');
}

/* Escape cmd.exe metacharacters when invoking .cmd/.bat via cmd.exe /d /s /c "..." */
static int append_cmd_arg(WBuf *b, const WCHAR *arg) {
    WBuf tmp = {0, 0, 0};
    if (!append_win32_arg(&tmp, arg)) {
        free(tmp.data);
        return 0;
    }
    const WCHAR *s = tmp.data ? tmp.data : L"";
    int in_quotes = 0;
    size_t backslashes = 0;
    for (size_t i = 0; s[i] != L'\0'; i++) {
        WCHAR c = s[i];
        if (c == L'"' && (backslashes & 1u) == 0) {
            in_quotes = !in_quotes;
        }
        if (!in_quotes &&
            (c == L'&' || c == L'|' || c == L'<' || c == L'>' ||
             c == L'^' || c == L'(' || c == L')')) {
            if (!wbuf_push(b, L'^')) { free(tmp.data); return 0; }
        }
        if (!wbuf_push(b, c)) { free(tmp.data); return 0; }
        backslashes = (c == L'\\') ? (backslashes + 1u) : 0u;
    }
    free(tmp.data);
    return 1;
}

static int ends_with_ci(const WCHAR *s, const WCHAR *suffix) {
    size_t sl = wcslen(s), sufl = wcslen(suffix);
    if (sl < sufl) return 0;
    return _wcsicmp(s + sl - sufl, suffix) == 0;
}

static int is_batch_script(const WCHAR *path) {
    return ends_with_ci(path, L".cmd") || ends_with_ci(path, L".bat");
}

static int file_exists_non_dir(const WCHAR *path) {
    DWORD attr = GetFileAttributesW(path);
    return (attr != INVALID_FILE_ATTRIBUTES) && ((attr & FILE_ATTRIBUTE_DIRECTORY) == 0);
}

typedef struct {
    WCHAR *key;
    WCHAR *entry;
} WEnvItem;

static int cmp_wenv(const void *a, const void *b) {
    const WEnvItem *ea = (const WEnvItem *)a;
    const WEnvItem *eb = (const WEnvItem *)b;
    return _wcsicmp(ea->key, eb->key);
}

static int wkey_in_list(const WCHAR *key, WCHAR **list, int32_t count) {
    for (int32_t i = 0; i < count; i++) {
        if (list[i] && _wcsicmp(key, list[i]) == 0) return 1;
    }
    return 0;
}

static WCHAR *build_win_env_block(
    const char *const *env_set_keys, const char *const *env_set_vals, int32_t env_set_count,
    const char *const *env_unset_keys, int32_t env_unset_count,
    int32_t clear_env,
    WCHAR **out_path, WCHAR **out_pathext,
    char *err_buf, int32_t err_cap) {

    *out_path = NULL;
    *out_pathext = NULL;

    WCHAR **w_unset = NULL;
    if (env_unset_count > 0) {
        w_unset = (WCHAR **)calloc((size_t)env_unset_count, sizeof(WCHAR *));
        if (!w_unset) { set_err(err_buf, err_cap, OOM, "out of memory"); return NULL; }
        for (int32_t i = 0; i < env_unset_count; i++) {
            w_unset[i] = utf8_to_wide(env_unset_keys[i]);
        }
    }
    WCHAR **w_set_k = NULL;
    WCHAR **w_set_v = NULL;
    if (env_set_count > 0) {
        w_set_k = (WCHAR **)calloc((size_t)env_set_count, sizeof(WCHAR *));
        w_set_v = (WCHAR **)calloc((size_t)env_set_count, sizeof(WCHAR *));
        if (!w_set_k || !w_set_v) {
            free(w_set_k); free(w_set_v);
            if (w_unset) { for (int32_t i = 0; i < env_unset_count; i++) free(w_unset[i]); free(w_unset); }
            set_err(err_buf, err_cap, OOM, "out of memory");
            return NULL;
        }
        for (int32_t i = 0; i < env_set_count; i++) {
            w_set_k[i] = utf8_to_wide(env_set_keys[i]);
            w_set_v[i] = utf8_to_wide(env_set_vals[i]);
        }
    }

    size_t cap = (size_t)(env_set_count > 0 ? env_set_count : 0) + 64u;
    WEnvItem *items = (WEnvItem *)calloc(cap, sizeof(WEnvItem));
    size_t n = 0;
    if (!items) {
        set_err(err_buf, err_cap, OOM, "out of memory");
        goto fail;
    }

    if (!clear_env) {
        LPWCH env_block = GetEnvironmentStringsW();
        if (env_block) {
            for (const WCHAR *cur = env_block; *cur != L'\0'; cur += wcslen(cur) + 1) {
                const WCHAR *eq = wcschr(cur, L'=');
                if (!eq || eq == cur) continue;
                size_t kl = (size_t)(eq - cur);
                WCHAR *k = (WCHAR *)malloc((kl + 1) * sizeof(WCHAR));
                if (!k) { FreeEnvironmentStringsW(env_block); goto fail; }
                memcpy(k, cur, kl * sizeof(WCHAR));
                k[kl] = L'\0';
                if (wkey_in_list(k, w_unset, env_unset_count) ||
                    wkey_in_list(k, w_set_k, env_set_count)) {
                    free(k);
                    continue;
                }
                if (n >= cap) {
                    cap *= 2;
                    WEnvItem *ni = (WEnvItem *)realloc(items, cap * sizeof(WEnvItem));
                    if (!ni) { free(k); FreeEnvironmentStringsW(env_block); goto fail; }
                    items = ni;
                }
                size_t el = wcslen(cur);
                WCHAR *e = (WCHAR *)malloc((el + 1) * sizeof(WCHAR));
                if (!e) { free(k); FreeEnvironmentStringsW(env_block); goto fail; }
                memcpy(e, cur, (el + 1) * sizeof(WCHAR));
                items[n].key = k;
                items[n].entry = e;
                n++;
            }
            FreeEnvironmentStringsW(env_block);
        }
    }

    for (int32_t i = 0; i < env_set_count; i++) {
        if (!w_set_k[i] || w_set_k[i][0] == L'\0') continue;
        if (n >= cap) {
            cap *= 2;
            WEnvItem *ni = (WEnvItem *)realloc(items, cap * sizeof(WEnvItem));
            if (!ni) goto fail;
            items = ni;
        }
        size_t kl = wcslen(w_set_k[i]);
        size_t vl = w_set_v[i] ? wcslen(w_set_v[i]) : 0;
        WCHAR *k = (WCHAR *)malloc((kl + 1) * sizeof(WCHAR));
        WCHAR *e = (WCHAR *)malloc((kl + 1 + vl + 1) * sizeof(WCHAR));
        if (!k || !e) { free(k); free(e); goto fail; }
        memcpy(k, w_set_k[i], (kl + 1) * sizeof(WCHAR));
        memcpy(e, w_set_k[i], kl * sizeof(WCHAR));
        e[kl] = L'=';
        if (vl > 0) memcpy(e + kl + 1, w_set_v[i], vl * sizeof(WCHAR));
        e[kl + 1 + vl] = L'\0';
        items[n].key = k;
        items[n].entry = e;
        n++;
    }

    if (n > 1) qsort(items, n, sizeof(WEnvItem), cmp_wenv);

    size_t total = 2; /* at least \0\0 */
    for (size_t i = 0; i < n; i++) {
        total += wcslen(items[i].entry) + 1;
        if (_wcsicmp(items[i].key, L"PATH") == 0) {
            const WCHAR *eq = wcschr(items[i].entry, L'=');
            if (eq) {
                free(*out_path);
                *out_path = _wcsdup(eq + 1);
            }
        } else if (_wcsicmp(items[i].key, L"PATHEXT") == 0) {
            const WCHAR *eq = wcschr(items[i].entry, L'=');
            if (eq) {
                free(*out_pathext);
                *out_pathext = _wcsdup(eq + 1);
            }
        }
    }

    WCHAR *block = (WCHAR *)calloc(total, sizeof(WCHAR));
    if (!block) goto fail;
    size_t pos = 0;
    for (size_t i = 0; i < n; i++) {
        size_t el = wcslen(items[i].entry);
        memcpy(block + pos, items[i].entry, (el + 1) * sizeof(WCHAR));
        pos += el + 1;
    }
    block[pos] = L'\0';

    for (size_t i = 0; i < n; i++) { free(items[i].key); free(items[i].entry); }
    free(items);
    if (w_unset) { for (int32_t i = 0; i < env_unset_count; i++) free(w_unset[i]); free(w_unset); }
    if (w_set_k) { for (int32_t i = 0; i < env_set_count; i++) free(w_set_k[i]); free(w_set_k); }
    if (w_set_v) { for (int32_t i = 0; i < env_set_count; i++) free(w_set_v[i]); free(w_set_v); }
    return block;

fail:
    if (items) {
        for (size_t i = 0; i < n; i++) { free(items[i].key); free(items[i].entry); }
        free(items);
    }
    if (w_unset) { for (int32_t i = 0; i < env_unset_count; i++) free(w_unset[i]); free(w_unset); }
    if (w_set_k) { for (int32_t i = 0; i < env_set_count; i++) free(w_set_k[i]); free(w_set_k); }
    if (w_set_v) { for (int32_t i = 0; i < env_set_count; i++) free(w_set_v[i]); free(w_set_v); }
    free(*out_path); *out_path = NULL;
    free(*out_pathext); *out_pathext = NULL;
    return NULL;
}

static int win_prog_ends_with_pathext(const WCHAR *prog, const WCHAR *exts) {
    size_t sl = wcslen(prog);
    const WCHAR *cur = exts;
    while (*cur != L'\0') {
        const WCHAR *semi = wcschr(cur, L';');
        size_t el = semi ? (size_t)(semi - cur) : wcslen(cur);
        if (el > 0 && sl >= el && _wcsnicmp(prog + sl - el, cur, el) == 0) {
            return 1;
        }
        if (!semi) break;
        cur = semi + 1;
    }
    return 0;
}

static WCHAR *resolve_win_try_exts(const WCHAR *base, const WCHAR *exts) {
    const WCHAR *cur = exts;
    while (*cur != L'\0') {
        const WCHAR *semi = wcschr(cur, L';');
        size_t el = semi ? (size_t)(semi - cur) : wcslen(cur);
        if (el > 0) {
            WBuf cand = {0, 0, 0};
            wbuf_push_str(&cand, base);
            for (size_t i = 0; i < el; i++) wbuf_push(&cand, cur[i]);
            if (cand.data && file_exists_non_dir(cand.data)) return cand.data;
            free(cand.data);
        }
        if (!semi) break;
        cur = semi + 1;
    }
    return NULL;
}

static WCHAR *resolve_win_program(const WCHAR *prog, const WCHAR *path_env, const WCHAR *pathext_env) {
    if (!prog || prog[0] == L'\0') return NULL;
    int has_sep = (wcschr(prog, L'\\') != NULL || wcschr(prog, L'/') != NULL || wcschr(prog, L':') != NULL);
    const WCHAR *exts = (pathext_env && pathext_env[0] != L'\0') ? pathext_env : L".COM;.EXE;.BAT;.CMD";
    int has_pathext = win_prog_ends_with_pathext(prog, exts);

    if (has_sep) {
        if (has_pathext) {
            if (file_exists_non_dir(prog)) return _wcsdup(prog);
            return resolve_win_try_exts(prog, exts);
        }
        WCHAR *with_ext = resolve_win_try_exts(prog, exts);
        if (with_ext) return with_ext;
        if (file_exists_non_dir(prog)) return _wcsdup(prog);
        return NULL;
    }

    if (!path_env || path_env[0] == L'\0') return NULL;
    WCHAR *bare_fallback = NULL;
    const WCHAR *pcur = path_env;
    while (*pcur != L'\0') {
        const WCHAR *psemi = wcschr(pcur, L';');
        size_t dl = psemi ? (size_t)(psemi - pcur) : wcslen(pcur);
        if (dl > 0) {
            WBuf base = {0, 0, 0};
            for (size_t i = 0; i < dl; i++) wbuf_push(&base, pcur[i]);
            if (base.len > 0 && base.data[base.len - 1] != L'\\' && base.data[base.len - 1] != L'/') {
                wbuf_push(&base, L'\\');
            }
            wbuf_push_str(&base, prog);
            if (base.data) {
                if (has_pathext) {
                    if (file_exists_non_dir(base.data)) {
                        free(bare_fallback);
                        return base.data;
                    }
                    WCHAR *cand = resolve_win_try_exts(base.data, exts);
                    if (cand) {
                        free(bare_fallback);
                        free(base.data);
                        return cand;
                    }
                    free(base.data);
                } else {
                    WCHAR *cand = resolve_win_try_exts(base.data, exts);
                    if (cand) {
                        free(bare_fallback);
                        free(base.data);
                        return cand;
                    }
                    if (!bare_fallback && file_exists_non_dir(base.data)) {
                        bare_fallback = base.data;
                    } else {
                        free(base.data);
                    }
                }
            }
        }
        if (!psemi) break;
        pcur = psemi + 1;
    }
    return bare_fallback;
}

static int build_win_cmdline(const WCHAR *resolved_exe, WCHAR **wargv, int32_t argc,
                             WCHAR **out_app, WCHAR **out_cmd) {
    WBuf cmd = {0, 0, 0};
    if (is_batch_script(resolved_exe)) {
        WCHAR sysroot[MAX_PATH];
        DWORD sr = GetEnvironmentVariableW(L"SystemRoot", sysroot, MAX_PATH);
        WBuf cmd_exe = {0, 0, 0};
        if (sr > 0 && sr < MAX_PATH - 32) {
            wbuf_push_str(&cmd_exe, sysroot);
            wbuf_push_str(&cmd_exe, L"\\System32\\cmd.exe");
        } else {
            wbuf_push_str(&cmd_exe, L"cmd.exe");
        }
        *out_app = cmd_exe.data;
        append_win32_arg(&cmd, cmd_exe.data);
        wbuf_push_str(&cmd, L" /d /s /c \"");
        append_cmd_arg(&cmd, resolved_exe);
        for (int32_t i = 1; i < argc; i++) {
            wbuf_push(&cmd, L' ');
            append_cmd_arg(&cmd, wargv[i]);
        }
        wbuf_push(&cmd, L'"');
        *out_cmd = cmd.data;
        return (*out_app != NULL && *out_cmd != NULL);
    }

    *out_app = _wcsdup(resolved_exe);
    append_win32_arg(&cmd, wargv[0]);
    for (int32_t i = 1; i < argc; i++) {
        wbuf_push(&cmd, L' ');
        append_win32_arg(&cmd, wargv[i]);
    }
    *out_cmd = cmd.data;
    return (*out_app != NULL && *out_cmd != NULL);
}

/* Create an overlapped parent-read / inheritable-child-write named pipe pair */
static int create_overlapped_read_pipe(HANDLE *parent_read, HANDLE *child_write,
                                       char *err_buf, int32_t err_cap) {
    LONG seq = InterlockedIncrement(&g_pipe_seq);
    WCHAR name[128];
    swprintf(name, 128, L"\\\\.\\pipe\\pion-proc-%lu-%ld",
             (unsigned long)GetCurrentProcessId(), (long)seq);

    HANDLE rd = CreateNamedPipeW(
        name,
        PIPE_ACCESS_INBOUND | FILE_FLAG_OVERLAPPED | FILE_FLAG_FIRST_PIPE_INSTANCE,
        PIPE_TYPE_BYTE | PIPE_WAIT,
        1, 65536, 65536, 0, NULL);
    if (rd == INVALID_HANDLE_VALUE) {
        set_win_err(err_buf, err_cap, "CreateNamedPipeW failed", GetLastError());
        return 0;
    }

    SECURITY_ATTRIBUTES sa;
    memset(&sa, 0, sizeof(sa));
    sa.nLength = sizeof(sa);
    sa.bInheritHandle = TRUE;

    HANDLE wr = CreateFileW(
        name, GENERIC_WRITE, 0, &sa, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
    if (wr == INVALID_HANDLE_VALUE) {
        DWORD e = GetLastError();
        CloseHandle(rd);
        set_win_err(err_buf, err_cap, "CreateFileW pipe client failed", e);
        return 0;
    }

    *parent_read = rd;
    *child_write = wr;
    return 1;
}

/* stdin of a `child_spawn` child: our write end is an overlapped named pipe
 * (so `pion_proc_communicate` can wait on it with the outputs), the child's
 * read end an ordinary synchronous handle. */
static int create_overlapped_write_pipe(HANDLE *parent_write, HANDLE *child_read,
                                        char *err_buf, int32_t err_cap) {
    LONG seq = InterlockedIncrement(&g_pipe_seq);
    WCHAR name[128];
    swprintf(name, 128, L"\\\\.\\pipe\\pion-proc-%lu-%ld",
             (unsigned long)GetCurrentProcessId(), (long)seq);

    HANDLE wr = CreateNamedPipeW(
        name,
        PIPE_ACCESS_OUTBOUND | FILE_FLAG_OVERLAPPED | FILE_FLAG_FIRST_PIPE_INSTANCE,
        PIPE_TYPE_BYTE | PIPE_WAIT,
        1, 65536, 65536, 0, NULL);
    if (wr == INVALID_HANDLE_VALUE) {
        set_win_err(err_buf, err_cap, "CreateNamedPipeW failed", GetLastError());
        return 0;
    }

    SECURITY_ATTRIBUTES sa;
    memset(&sa, 0, sizeof(sa));
    sa.nLength = sizeof(sa);
    sa.bInheritHandle = TRUE;

    HANDLE rd = CreateFileW(
        name, GENERIC_READ, 0, &sa, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
    if (rd == INVALID_HANDLE_VALUE) {
        DWORD e = GetLastError();
        CloseHandle(wr);
        set_win_err(err_buf, err_cap, "CreateFileW pipe client failed", e);
        return 0;
    }

    *parent_write = wr;
    *child_read = rd;
    return 1;
}

static HANDLE create_kill_job(void) {
    HANDLE job = CreateJobObjectW(NULL, NULL);
    if (!job) return NULL;
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION info;
    memset(&info, 0, sizeof(info));
    /* BREAKAWAY_OK: a descendant that explicitly asks for
     * CREATE_BREAKAWAY_FROM_JOB (`spawn_detached`) may leave; every other
     * descendant stays in the job and dies with it. */
    info.BasicLimitInformation.LimitFlags =
        JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE | JOB_OBJECT_LIMIT_BREAKAWAY_OK;
    if (!SetInformationJobObject(job, JobObjectExtendedLimitInformation, &info, sizeof(info))) {
        CloseHandle(job);
        return NULL;
    }
    return job;
}

/* Why `prog` did not resolve: a directory named explicitly is IsADirectory,
 * anything else NotFound (a missing file, a name in no PATH directory). */
static void report_unresolved(const WCHAR *wprog, const char *prog, const WCHAR *path_env,
                              char *err_buf, int32_t err_cap) {
    int has_sep = (wcschr(wprog, L'\\') != NULL || wcschr(wprog, L'/') != NULL || wcschr(wprog, L':') != NULL);
    if (has_sep) {
        DWORD attr = GetFileAttributesW(wprog);
        if (attr != INVALID_FILE_ATTRIBUTES && (attr & FILE_ATTRIBUTE_DIRECTORY)) {
            set_errf(err_buf, err_cap, PION_IOERR_IS_A_DIRECTORY, 0, "executable not found: %s is a directory", prog);
            return;
        }
    } else if (!path_env || path_env[0] == L'\0') {
        set_errf(err_buf, err_cap, PION_IOERR_NOT_FOUND, ERROR_FILE_NOT_FOUND, "executable not found (empty PATH): %s", prog);
        return;
    }
    set_errf(err_buf, err_cap, PION_IOERR_NOT_FOUND, ERROR_FILE_NOT_FOUND, "executable not found: %s", prog);
}

/* argv (UTF-8) + env options -> CreateProcessW inputs: application name,
 * command line (PATH + PATHEXT resolution, `.cmd`/`.bat` via cmd.exe /d /s /c
 * with metacharacter escaping) and a sorted UTF-16 environment block. */
static int prepare_win_launch(
    const char *const *argv, int32_t argc,
    const char *const *env_set_keys, const char *const *env_set_vals, int32_t env_set_count,
    const char *const *env_unset_keys, int32_t env_unset_count,
    int32_t clear_env,
    WCHAR **out_app, WCHAR **out_cmd, WCHAR **out_env,
    char *err_buf, int32_t err_cap) {

    *out_app = NULL;
    *out_cmd = NULL;
    *out_env = NULL;
    if (!argv || argc <= 0) {
        set_err(err_buf, err_cap, BADARG, "argv must not be empty");
        return 0;
    }

    WCHAR **wargv = (WCHAR **)calloc((size_t)argc, sizeof(WCHAR *));
    if (!wargv) { set_err(err_buf, err_cap, OOM, "out of memory"); return 0; }
    for (int32_t i = 0; i < argc; i++) {
        wargv[i] = utf8_to_wide(argv[i]);
        if (!wargv[i]) {
            for (int32_t j = 0; j < i; j++) free(wargv[j]);
            free(wargv);
            set_err(err_buf, err_cap, BADARG, "invalid UTF-8 in argv");
            return 0;
        }
    }

    WCHAR *path_env = NULL, *pathext_env = NULL;
    WCHAR *env_block = build_win_env_block(
        env_set_keys, env_set_vals, env_set_count,
        env_unset_keys, env_unset_count, clear_env,
        &path_env, &pathext_env, err_buf, err_cap);
    if (!env_block) {
        for (int32_t i = 0; i < argc; i++) free(wargv[i]);
        free(wargv);
        return 0;
    }

    WCHAR *resolved = resolve_win_program(wargv[0], path_env, pathext_env);
    if (!resolved) report_unresolved(wargv[0], argv[0], path_env, err_buf, err_cap);
    free(path_env);
    free(pathext_env);
    if (!resolved) {
        free(env_block);
        for (int32_t i = 0; i < argc; i++) free(wargv[i]);
        free(wargv);
        return 0;
    }

    WCHAR *app_name = NULL, *cmd_line = NULL;
    if (!build_win_cmdline(resolved, wargv, argc, &app_name, &cmd_line)) {
        free(resolved); free(env_block); free(app_name); free(cmd_line);
        for (int32_t i = 0; i < argc; i++) free(wargv[i]);
        free(wargv);
        set_err(err_buf, err_cap, OOM, "out of memory building command line");
        return 0;
    }
    free(resolved);
    for (int32_t i = 0; i < argc; i++) free(wargv[i]);
    free(wargv);
    *out_app = app_name;
    *out_cmd = cmd_line;
    *out_env = env_block;
    return 1;
}

/* ---- Standard streams (`Stdio`) ------------------------------------------
 * kind: 0 = inherit (an inheritable duplicate of the caller's std handle),
 * 1 = NUL, 2 = file (stdin reads it; stdout / stderr create or truncate it),
 * 3 = append (FILE_APPEND_DATA: every write lands at the end), 4 = pipe
 * (an overlapped named pipe whose other end the child gets as an ordinary
 * handle: we keep the write end of stdin and the read ends of stdout /
 * stderr). */
#define PION_STDIO_INHERIT 0
#define PION_STDIO_NULL 1
#define PION_STDIO_FILE 2
#define PION_STDIO_APPEND 3
#define PION_STDIO_PIPE 4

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

/* Opens the three child std handles (inheritable) and, for pipes, our ends
 * in `parent` (not inheritable). `detached`: inherit is NUL. A NULL slot
 * means "no handle" (the caller has none to share). */
static int open_win_stdio(const int32_t kinds[3], const char *const paths[3], int detached,
                          HANDLE out[3], HANDLE parent[3], char *err_buf, int32_t err_cap) {
    static const DWORD std_ids[3] = {STD_INPUT_HANDLE, STD_OUTPUT_HANDLE, STD_ERROR_HANDLE};
    static const char *const names[3] = {"stdin", "stdout", "stderr"};
    HANDLE self = GetCurrentProcess();
    SECURITY_ATTRIBUTES sa;
    memset(&sa, 0, sizeof(sa));
    sa.nLength = sizeof(sa);
    sa.bInheritHandle = TRUE;
    for (int i = 0; i < 3; i++) out[i] = parent[i] = NULL;
    for (int i = 0; i < 3; i++) {
        int32_t kind = kinds[i];
        if (kind == PION_STDIO_INHERIT && detached) kind = PION_STDIO_NULL;
        if (kind == PION_STDIO_INHERIT) {
            HANDLE h = GetStdHandle(std_ids[i]);
            if (h && h != INVALID_HANDLE_VALUE &&
                !DuplicateHandle(self, h, self, &out[i], 0, TRUE, DUPLICATE_SAME_ACCESS)) {
                out[i] = NULL;
            }
            continue;
        }
        if (kind == PION_STDIO_PIPE) {
            if (i == 0) {
                if (!create_overlapped_write_pipe(&parent[0], &out[0], err_buf, err_cap)) goto fail;
            } else if (!create_overlapped_read_pipe(&parent[i], &out[i], err_buf, err_cap)) {
                goto fail;
            }
            continue;
        }
        WCHAR *wpath = NULL;
        if (kind == PION_STDIO_NULL) {
            wpath = _wcsdup(L"NUL");
        } else if (kind == PION_STDIO_FILE || kind == PION_STDIO_APPEND) {
            if (!paths[i] || paths[i][0] == '\0') {
                set_errf(err_buf, err_cap, BADARG, 0, "%s redirect: empty path", names[i]);
                goto fail;
            }
            wpath = utf8_to_wide_strict(paths[i]);
            if (!wpath) {
                set_errf(err_buf, err_cap, BADARG, 0, "%s redirect: path is not valid UTF-8", names[i]);
                goto fail;
            }
        } else {
            set_errf(err_buf, err_cap, BADARG, 0, "%s redirect: invalid kind %d", names[i], (int)kind);
            goto fail;
        }
        if (!wpath) {
            set_err(err_buf, err_cap, OOM, "out of memory");
            goto fail;
        }
        DWORD access = GENERIC_READ, disp = OPEN_EXISTING;
        if (i > 0) {
            access = (kind == PION_STDIO_APPEND) ? (FILE_APPEND_DATA | SYNCHRONIZE) : GENERIC_WRITE;
            disp = (kind == PION_STDIO_FILE) ? CREATE_ALWAYS : (kind == PION_STDIO_APPEND ? OPEN_ALWAYS : OPEN_EXISTING);
        }
        HANDLE h = CreateFileW(wpath, access, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                               &sa, disp, FILE_ATTRIBUTE_NORMAL, NULL);
        DWORD e = GetLastError();
        free(wpath);
        if (h == INVALID_HANDLE_VALUE) {
            char ctx[96];
            snprintf(ctx, sizeof(ctx), "%s redirect: CreateFileW %s failed", names[i],
                     kind == PION_STDIO_NULL ? "NUL" : "file");
            set_win_err(err_buf, err_cap, ctx, e);
            goto fail;
        }
        out[i] = h;
    }
    return 1;
fail:
    for (int i = 0; i < 3; i++) {
        if (out[i]) CloseHandle(out[i]);
        if (parent[i]) CloseHandle(parent[i]);
        out[i] = parent[i] = NULL;
    }
    return 0;
}

/* The `cwd` a launch would use, checked before CreateProcessW (which says
 * ERROR_DIRECTORY for a missing directory and for a file alike): NotFound /
 * NotADirectory naming the cwd. */
static int check_win_cwd(const WCHAR *wcwd, const char *cwd, char *err_buf, int32_t err_cap) {
    if (!wcwd) return 1;
    DWORD attr = GetFileAttributesW(wcwd);
    if (attr == INVALID_FILE_ATTRIBUTES) {
        DWORD e = GetLastError();
        char ctx[96];
        snprintf(ctx, sizeof(ctx), "cwd %.60s", cwd);
        set_win_err(err_buf, err_cap, ctx, e);
        return 0;
    }
    if (!(attr & FILE_ATTRIBUTE_DIRECTORY)) {
        set_errf(err_buf, err_cap, PION_IOERR_NOT_A_DIRECTORY, ERROR_DIRECTORY, "cwd %s: not a directory", cwd);
        return 0;
    }
    return 1;
}

#define PION_LAUNCH_INHERIT 0 /* bound atomically into a kill-on-close job */
#define PION_LAUNCH_EXEC 1    /* shares the console, no job of ours */
#define PION_LAUNCH_DETACHED 2 /* no console, new group, out of our job */
#define PION_LAUNCH_PIPED 3   /* `child_spawn`: as INHERIT, but never on our console */

#define PION_JOB_BIND_NONE 0
#define PION_JOB_BIND_ATOMIC_JOB_LIST 1
#define PION_JOB_BIND_SUSPENDED_ASSIGN 2

static WCHAR *win_dup_wide(const WCHAR *s) {
    if (!s) return NULL;
    SIZE_T bytes = (wcslen(s) + 1) * sizeof(WCHAR);
    WCHAR *copy = (WCHAR *)malloc(bytes);
    if (copy) memcpy(copy, s, bytes);
    return copy;
}

/* Builds a PROC_THREAD_ATTRIBUTE_LIST with the requested subset of
 * HANDLE_LIST, PSEUDOCONSOLE, and JOB_LIST.
 *
 * When `job_ptr` is non-NULL, Windows 10+ binds the child into *job_ptr
 * atomically inside CreateProcessW via PROC_THREAD_ATTRIBUTE_JOB_LIST so no
 * CREATE_SUSPENDED window exists where a parent crash leaves a permanently
 * suspended process outside the kill-on-close Job Object. If
 * UpdateProcThreadAttribute(..., PROC_THREAD_ATTRIBUTE_JOB_LIST, ...) itself
 * fails (older Windows), we rebuild without JOB_LIST and leave
 * *out_job_in_list as 0 so the caller falls back to CREATE_SUSPENDED +
 * immediate AssignProcessToJobObject + ResumeThread.
 *
 * Returns NULL with *out_err == 0 only when there are no attributes to attach
 * (including after stripping an unsupported JOB_LIST when n_inherit == 0 and
 * hpc == NULL). Any non-zero *out_err is a fatal attribute-list failure. */
static LPPROC_THREAD_ATTRIBUTE_LIST build_win_attr_list(
    HANDLE *inherit_list, DWORD n_inherit,
    PionHPCON hpc,
    HANDLE *job_ptr,
    int *out_job_in_list,
    DWORD *out_err) {

    DWORD count = (n_inherit > 0 ? 1u : 0u) + (hpc ? 1u : 0u) + (job_ptr ? 1u : 0u);
    *out_job_in_list = 0;
    *out_err = 0;
    if (count == 0) return NULL;

    SIZE_T attr_size = 0;
    InitializeProcThreadAttributeList(NULL, count, 0, &attr_size);
    if (attr_size == 0) {
        DWORD e = GetLastError();
        *out_err = e ? e : ERROR_INVALID_PARAMETER;
        return NULL;
    }
    LPPROC_THREAD_ATTRIBUTE_LIST attr_list = (LPPROC_THREAD_ATTRIBUTE_LIST)malloc(attr_size);
    if (!attr_list) {
        /* Do not leave stale ERROR_INSUFFICIENT_BUFFER from the size probe. */
        SetLastError(ERROR_NOT_ENOUGH_MEMORY);
        *out_err = ERROR_NOT_ENOUGH_MEMORY;
        return NULL;
    }
    if (!InitializeProcThreadAttributeList(attr_list, count, 0, &attr_size)) {
        DWORD e = GetLastError();
        free(attr_list);
        *out_err = e ? e : ERROR_OUTOFMEMORY;
        return NULL;
    }
    if (n_inherit > 0 && !UpdateProcThreadAttribute(
            attr_list, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST,
            inherit_list, (SIZE_T)n_inherit * sizeof(HANDLE), NULL, NULL)) {
        DWORD e = GetLastError();
        DeleteProcThreadAttributeList(attr_list);
        free(attr_list);
        *out_err = e ? e : ERROR_INVALID_PARAMETER;
        return NULL;
    }
    if (hpc && !UpdateProcThreadAttribute(
            attr_list, 0, PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE,
            hpc, sizeof(hpc), NULL, NULL)) {
        DWORD e = GetLastError();
        DeleteProcThreadAttributeList(attr_list);
        free(attr_list);
        *out_err = e ? e : ERROR_INVALID_PARAMETER;
        return NULL;
    }
    if (job_ptr) {
        if (UpdateProcThreadAttribute(
                attr_list, 0, PROC_THREAD_ATTRIBUTE_JOB_LIST,
                job_ptr, sizeof(HANDLE), NULL, NULL)) {
            *out_job_in_list = 1;
        } else {
            DeleteProcThreadAttributeList(attr_list);
            free(attr_list);
            if (n_inherit == 0 && !hpc) return NULL;
            return build_win_attr_list(inherit_list, n_inherit, hpc, NULL, out_job_in_list, out_err);
        }
    }
    return attr_list;
}

static int win_is_job_list_retry_err(DWORD err) {
    return err == ERROR_NOT_SUPPORTED ||
           err == ERROR_INVALID_PARAMETER ||
           err == ERROR_ACCESS_DENIED;
}

/* Calls CreateProcessW with optional atomic Job Object binding via
 * PROC_THREAD_ATTRIBUTE_JOB_LIST (no CREATE_SUSPENDED on Windows 10/11).
 *
 * `*io_job` stays alive and unmodified across CreateProcessW and
 * DeleteProcThreadAttributeList. On success, `*io_job` holds the job handle
 * (or NULL if no job was requested or graceful degradation dropped it) and
 * `pi->hThread` remains open for the caller to close (the child is already
 * running in every case). On failure:
 *   - `*out_attr_failed != 0`: attribute-list construction failed.
 *   - `*out_job_failed != 0`: `kill_group_on_reap` required a job and
 *     AssignProcessToJobObject failed (child already terminated and closed).
 *   - Otherwise CreateProcessW itself failed with `*out_err`.
 * `*io_job` ownership remains with the caller on failure too. */
static int win_create_process_with_job(
    WCHAR *app_name, WCHAR *cmd_line,
    HANDLE *inherit_list, DWORD n_inherit,
    PionHPCON hpc,
    const HANDLE std_h[3], int set_std_handles,
    DWORD base_cflags,
    WCHAR *env_block, WCHAR *wcwd,
    HANDLE *io_job, int kill_group_on_reap, int reset_ctrl_c,
    PROCESS_INFORMATION *pi,
    int *out_job_bind_mode,
    int *out_attr_failed, int *out_job_failed, DWORD *out_err) {

    HANDLE job = io_job ? *io_job : NULL;
    int job_in_list = 0;
    DWORD ae = 0;
    if (out_job_bind_mode) *out_job_bind_mode = PION_JOB_BIND_NONE;
    *out_attr_failed = 0;
    *out_job_failed = 0;
    *out_err = 0;

    LPPROC_THREAD_ATTRIBUTE_LIST attr_list =
        build_win_attr_list(inherit_list, n_inherit, hpc, job ? &job : NULL, &job_in_list, &ae);
    if (ae != 0) {
        *out_attr_failed = 1;
        *out_err = ae;
        return 0;
    }

    /* CreateProcessW may modify lpCommandLine in place; preserve an unmodified
     * copy before the first call so a JOB_LIST fallback retry never reuses a
     * mutated buffer. */
    WCHAR *cmd_retry = NULL;
    if (job_in_list && cmd_line) {
        cmd_retry = win_dup_wide(cmd_line);
        if (!cmd_retry) {
            if (attr_list) {
                DeleteProcThreadAttributeList(attr_list);
                free(attr_list);
            }
            SetLastError(ERROR_NOT_ENOUGH_MEMORY);
            *out_attr_failed = 1;
            *out_err = ERROR_NOT_ENOUGH_MEMORY;
            return 0;
        }
    }

    STARTUPINFOEXW siex;
    memset(&siex, 0, sizeof(siex));
    if (set_std_handles) {
        siex.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
        siex.StartupInfo.hStdInput = std_h[0];
        siex.StartupInfo.hStdOutput = std_h[1];
        siex.StartupInfo.hStdError = std_h[2];
    }
    DWORD cflags = base_cflags;
    if (attr_list) {
        siex.StartupInfo.cb = sizeof(siex);
        siex.lpAttributeList = attr_list;
        cflags |= EXTENDED_STARTUPINFO_PRESENT;
    } else {
        siex.StartupInfo.cb = sizeof(siex.StartupInfo);
    }

    BOOL b_inherit = (n_inherit > 0) ? TRUE : FALSE;
    int need_suspend = (job != NULL && !job_in_list);
    int tried_suspended = 0;
    BOOL ok = win_call_create_process(
        app_name, cmd_line, b_inherit,
        cflags | (need_suspend ? CREATE_SUSPENDED : 0),
        env_block, wcwd, &siex.StartupInfo, pi, reset_ctrl_c);
    DWORD ce = ok ? 0 : GetLastError();
    if (ok) {
        tried_suspended = need_suspend;
    } else if (job_in_list && win_is_job_list_retry_err(ce)) {
        /* Distinguish JOB_LIST rejection (e.g. non-nested job or older kernel)
         * from a real executable error such as ERROR_ACCESS_DENIED on a bad
         * path. Keep `job` and retry once with the unmodified command line
         * copy, no JOB_LIST, and CREATE_SUSPENDED + immediate assign so a
         * transient/unexpected ACCESS_DENIED does not weaken containment to no
         * job; only AssignProcessToJobObject failure degrades to job = NULL
         * when kill_group_on_reap is off. */
        if (attr_list) {
            DeleteProcThreadAttributeList(attr_list);
            free(attr_list);
            attr_list = NULL;
        }
        int unused_job_in_list = 0;
        DWORD ae2 = 0;
        attr_list = build_win_attr_list(inherit_list, n_inherit, hpc, NULL, &unused_job_in_list, &ae2);
        if (ae2 != 0) {
            free(cmd_retry);
            *out_attr_failed = 1;
            *out_err = ae2;
            return 0;
        }
        siex.lpAttributeList = attr_list;
        siex.StartupInfo.cb = attr_list ? sizeof(siex) : sizeof(siex.StartupInfo);
        cflags = base_cflags | (attr_list ? EXTENDED_STARTUPINFO_PRESENT : 0);
        ok = win_call_create_process(
            app_name, cmd_retry ? cmd_retry : cmd_line, b_inherit,
            cflags | CREATE_SUSPENDED,
            env_block, wcwd, &siex.StartupInfo, pi, reset_ctrl_c);
        ce = ok ? 0 : GetLastError();
        tried_suspended = ok ? 1 : 0;
    }

    if (ok && job) {
        if (!tried_suspended) {
            if (out_job_bind_mode) *out_job_bind_mode = PION_JOB_BIND_ATOMIC_JOB_LIST;
        } else {
            /* Fallback (UpdateProcThreadAttribute or CreateProcessW rejected
             * JOB_LIST): assign immediately with no intervening
             * free/CloseHandle (the spawn lock is already released). */
            BOOL assigned = AssignProcessToJobObject(job, pi->hProcess);
            DWORD je = assigned ? 0 : GetLastError();
            if (!assigned) {
                if (kill_group_on_reap) {
                    TerminateProcess(pi->hProcess, 137);
                    CloseHandle(pi->hThread);
                    CloseHandle(pi->hProcess);
                    memset(pi, 0, sizeof(*pi));
                    if (attr_list) {
                        DeleteProcThreadAttributeList(attr_list);
                        free(attr_list);
                    }
                    free(cmd_retry);
                    *out_job_failed = 1;
                    *out_err = je ? je : ERROR_NOT_SUPPORTED;
                    return 0;
                }
                ResumeThread(pi->hThread);
                if (attr_list) {
                    DeleteProcThreadAttributeList(attr_list);
                    free(attr_list);
                }
                free(cmd_retry);
                CloseHandle(job);
                *io_job = NULL;
                if (out_job_bind_mode) *out_job_bind_mode = PION_JOB_BIND_NONE;
                return 1;
            }
            ResumeThread(pi->hThread);
            if (out_job_bind_mode) *out_job_bind_mode = PION_JOB_BIND_SUSPENDED_ASSIGN;
        }
    }

    if (attr_list) {
        DeleteProcThreadAttributeList(attr_list);
        free(attr_list);
    }
    free(cmd_retry);
    if (io_job) *io_job = job;
    if (!ok) {
        *out_err = ce;
        return 0;
    }
    return 1;
}

/* Common CreateProcessW path for every argv launch but the PTY: std handles
 * (inherited, redirected, pipes or NUL) whitelisted through
 * PROC_THREAD_ATTRIBUTE_HANDLE_LIST so no other inheritable handle leaks, and
 * PION_LAUNCH_INHERIT / PION_LAUNCH_PIPED bound atomically into a kill-on-close
 * Job Object via PROC_THREAD_ATTRIBUTE_JOB_LIST.
 * `parent` receives our ends of pipes (closed on failure). */
static int win_launch(
    const char *const *argv, int32_t argc,
    const char *cwd,
    const char *const *env_set_keys, const char *const *env_set_vals, int32_t env_set_count,
    const char *const *env_unset_keys, int32_t env_unset_count,
    int32_t clear_env, int32_t flags,
    const int32_t kinds[3], const char *const paths[3],
    int mode, int kill_group_on_reap,
    PROCESS_INFORMATION *pi, HANDLE parent[3], HANDLE *out_job, int *out_job_bind_mode,
    char *err_buf, int32_t err_cap) {

    ensure_init();
    memset(pi, 0, sizeof(*pi));
    for (int i = 0; i < 3; i++) parent[i] = NULL;
    if (out_job) *out_job = NULL;
    if (out_job_bind_mode) *out_job_bind_mode = PION_JOB_BIND_NONE;
    WCHAR *app_name = NULL, *cmd_line = NULL, *env_block = NULL;
    if (!prepare_win_launch(argv, argc, env_set_keys, env_set_vals, env_set_count,
                            env_unset_keys, env_unset_count, clear_env,
                            &app_name, &cmd_line, &env_block, err_buf, err_cap)) {
        return 0;
    }
    WCHAR *wcwd = NULL;
    if (!cwd_to_wide(cwd, &wcwd, err_buf, err_cap) || !check_win_cwd(wcwd, cwd, err_buf, err_cap)) {
        free(wcwd); free(app_name); free(cmd_line); free(env_block);
        return 0;
    }

    int use_job = (mode == PION_LAUNCH_INHERIT || mode == PION_LAUNCH_PIPED);
    HANDLE job = NULL;
    if (use_job) {
        job = create_kill_job();
        DWORD job_err = job ? 0 : GetLastError();
        if (!job && kill_group_on_reap) {
            free(wcwd); free(app_name); free(cmd_line); free(env_block);
            set_win_err(err_buf, err_cap,
                        "kill_group_on_reap: the child could not be put in a Job Object",
                        job_err ? job_err : ERROR_NOT_SUPPORTED);
            return 0;
        }
    }

    HANDLE std_h[3];
    if (!open_win_stdio(kinds, paths, mode == PION_LAUNCH_DETACHED, std_h, parent, err_buf, err_cap)) {
        if (job) CloseHandle(job);
        free(wcwd); free(app_name); free(cmd_line); free(env_block);
        return 0;
    }

    HANDLE inherit_list[3];
    DWORD n_inherit = 0;
    for (int i = 0; i < 3; i++) {
        if (!std_h[i]) continue;
        int dup = 0;
        for (DWORD j = 0; j < n_inherit; j++) dup |= (inherit_list[j] == std_h[i]);
        if (!dup) inherit_list[n_inherit++] = std_h[i];
    }

    DWORD base_cflags = CREATE_UNICODE_ENVIRONMENT;
    if (flags & 1) base_cflags |= CREATE_NEW_PROCESS_GROUP;
    int breakaway = 0;
    if (mode == PION_LAUNCH_DETACHED) {
        base_cflags |= DETACHED_PROCESS | CREATE_NEW_PROCESS_GROUP;
        BOOL in_job = FALSE;
        if (IsProcessInJob(GetCurrentProcess(), NULL, &in_job) && in_job) {
            base_cflags |= CREATE_BREAKAWAY_FROM_JOB;
            breakaway = 1;
        }
    } else if (mode == PION_LAUNCH_PIPED) {
        base_cflags |= CREATE_NO_WINDOW;
    } else if (GetConsoleCP() == 0) {
        base_cflags |= CREATE_NO_WINDOW; /* caller has no console */
    }

    int attr_failed = 0, job_failed = 0, job_bind_mode = PION_JOB_BIND_NONE;
    DWORD ce = 0;
    int ok = win_create_process_with_job(
        app_name, cmd_line, inherit_list, n_inherit, NULL,
        std_h, n_inherit > 0 ? 1 : 0, base_cflags,
        env_block, wcwd, use_job ? &job : NULL, kill_group_on_reap, 0,
        pi, &job_bind_mode, &attr_failed, &job_failed, &ce);

    for (int i = 0; i < 3; i++) if (std_h[i]) CloseHandle(std_h[i]);
    free(wcwd); free(app_name); free(cmd_line); free(env_block);

    if (!ok) {
        if (job) CloseHandle(job);
        for (int i = 0; i < 3; i++) {
            if (parent[i]) CloseHandle(parent[i]);
            parent[i] = NULL;
        }
        if (attr_failed) {
            set_win_err(err_buf, err_cap, "process attribute list failed", ce);
        } else if (job_failed) {
            set_win_err(err_buf, err_cap,
                        "kill_group_on_reap: the child could not be put in a Job Object", ce);
        } else if (breakaway && ce == ERROR_ACCESS_DENIED) {
            /* Not a file permission: this environment cannot detach at all. */
            set_win_err_kind(err_buf, err_cap, PION_IOERR_UNSUPPORTED,
                             "spawn_detached: this process's Job Object does not allow breakaway "
                             "(CREATE_BREAKAWAY_FROM_JOB refused), so the child could not outlive it", ce);
        } else {
            const char *what = mode == PION_LAUNCH_DETACHED ? "spawn_detached failed" :
                               mode == PION_LAUNCH_EXEC ? "exec failed" : "spawn failed";
            char ctx[160];
            snprintf(ctx, sizeof(ctx), "%s: CreateProcessW %.100s failed", what, argv[0]);
            set_win_err(err_buf, err_cap, ctx, ce);
        }
        return 0;
    }
    if (out_job) *out_job = job;
    if (out_job_bind_mode) *out_job_bind_mode = job_bind_mode;
    return 1;
}

/* Records the exit of a child whose process handle is signalled. With
 * kill_group_on_reap, what is left of its Job Object is ended right away
 * (POSIX kills its process group at the same point); the child's own exit
 * code was read before, so it is the one reported. Called with p->cs held. */
static void record_exit(PionProc *p, DWORD code) {
    if (p->reaped) return;
    p->reaped = 1;
    p->exit_kind = 0;
    p->exit_code = (int)code;
    if (p->kill_group_on_reap && p->h_job) (void)TerminateJobObject(p->h_job, 137);
}

/* Registers a launched, already-running child (bound atomically into `job`
 * by win_launch on Windows 10/11, or via immediate AssignProcessToJobObject
 * on older Windows). NULL (and the tree ended) on failure. */
static int64_t register_child(PROCESS_INFORMATION *pi, HANDLE parent[3], HANDLE job,
                            int job_bind_mode, int new_group, int kill_group_on_reap,
                            int keep_tree_on_close, char *err_buf, int32_t err_cap) {
    CloseHandle(pi->hThread);

    PionProc *p = (PionProc *)calloc(1, sizeof(PionProc));
    int64_t handle = 0;
    if (p) {
        InitializeCriticalSection(&p->cs);
        p->refcnt = 1;
        p->pid = pi->dwProcessId;
        p->h_proc = pi->hProcess;
        p->h_job = job;
        p->h_stdin = parent[0];
        p->h_stdout = parent[1];
        p->h_stderr = parent[2];
        p->is_pty = 0;
        p->new_group = new_group;
        p->kill_group_on_reap = kill_group_on_reap;
        p->keep_tree_on_close = keep_tree_on_close;
        p->job_bind_mode = job_bind_mode;
        handle = slot_register(p);
    }
    if (!handle) {
        if (job) { TerminateJobObject(job, 137); CloseHandle(job); }
        else TerminateProcess(pi->hProcess, 137);
        CloseHandle(pi->hProcess);
        for (int i = 0; i < 3; i++) if (parent[i]) CloseHandle(parent[i]);
        if (p) {
            DeleteCriticalSection(&p->cs);
            free(p);
            set_err(err_buf, err_cap, PION_IOERR_OTHER, "too many active child processes");
        } else {
            set_err(err_buf, err_cap, OOM, "out of memory");
        }
        return 0;
    }
    return handle;
}

static int64_t spawn_core(
    const char *const *argv, int32_t argc,
    const char *cwd,
    const char *const *env_set_keys, const char *const *env_set_vals, int32_t env_set_count,
    const char *const *env_unset_keys, int32_t env_unset_count,
    int32_t clear_env, int32_t flags,
    const int32_t kinds[3], const char *const paths[3], int mode,
    char *err_buf, int32_t err_cap) {
    PROCESS_INFORMATION pi;
    HANDLE parent[3];
    HANDLE job = NULL;
    int job_bind_mode = PION_JOB_BIND_NONE;
    int kill_group_on_reap = (flags & 4) != 0;
    if (!win_launch(argv, argc, cwd, env_set_keys, env_set_vals, env_set_count,
                    env_unset_keys, env_unset_count, clear_env, flags, kinds, paths,
                    mode, kill_group_on_reap, &pi, parent, &job, &job_bind_mode, err_buf, err_cap)) {
        return 0;
    }
    return register_child(&pi, parent, job, job_bind_mode, (flags & 1) != 0, kill_group_on_reap, (flags & 8) != 0, err_buf, err_cap);
}

/* `child_spawn`: three pipes, never on our console (CREATE_NO_WINDOW). */
int64_t pion_proc_spawn(
    const char *const *argv, int32_t argc,
    const char *cwd,
    const char *const *env_set_keys, const char *const *env_set_vals, int32_t env_set_count,
    const char *const *env_unset_keys, int32_t env_unset_count,
    int32_t clear_env,
    int32_t flags,
    char *err_buf, int32_t err_cap) {
    const int32_t kinds[3] = {PION_STDIO_PIPE, PION_STDIO_PIPE, PION_STDIO_PIPE};
    const char *const paths[3] = {"", "", ""};
    return spawn_core(argv, argc, cwd, env_set_keys, env_set_vals, env_set_count,
                      env_unset_keys, env_unset_count, clear_env, flags, kinds, paths,
                      PION_LAUNCH_PIPED, err_buf, err_cap);
}

/* Inherit mode: the child gets inheritable duplicates of the caller's
 * standard handles (console or redirected, or a `Stdio` redirection) and
 * shares the caller's console (Ctrl+C reaches both; CREATE_NO_WINDOW only
 * when the caller has no console). Job Object tree cleanup as usual. */
int64_t pion_proc_spawn_inherit(
    const char *const *argv, int32_t argc,
    const char *cwd,
    const char *const *env_set_keys, const char *const *env_set_vals, int32_t env_set_count,
    const char *const *env_unset_keys, int32_t env_unset_count,
    int32_t clear_env,
    int32_t flags,
    int32_t in_kind, const char *in_path,
    int32_t out_kind, const char *out_path,
    int32_t err_kind, const char *err_path,
    char *err_buf, int32_t err_cap) {
    const int32_t kinds[3] = {in_kind, out_kind, err_kind};
    const char *const paths[3] = {in_path, out_path, err_path};
    return spawn_core(argv, argc, cwd, env_set_keys, env_set_vals, env_set_count,
                      env_unset_keys, env_unset_count, clear_env, flags, kinds, paths,
                      PION_LAUNCH_INHERIT, err_buf, err_cap);
}

/* `start`: as inherit mode, each stream as `kinds` says (pipes included). */
int64_t pion_proc_spawn2(
    const char *const *argv, int32_t argc,
    const char *cwd,
    const char *const *env_set_keys, const char *const *env_set_vals, int32_t env_set_count,
    const char *const *env_unset_keys, int32_t env_unset_count,
    int32_t clear_env,
    int32_t flags,
    int32_t in_kind, const char *in_path,
    int32_t out_kind, const char *out_path,
    int32_t err_kind, const char *err_path,
    char *err_buf, int32_t err_cap) {
    const int32_t kinds[3] = {in_kind, out_kind, err_kind};
    const char *const paths[3] = {in_path, out_path, err_path};
    return spawn_core(argv, argc, cwd, env_set_keys, env_set_vals, env_set_count,
                      env_unset_keys, env_unset_count, clear_env, flags, kinds, paths,
                      PION_LAUNCH_INHERIT, err_buf, err_cap);
}

int64_t pion_proc_pty_spawn(
    const char *const *argv, int32_t argc,
    int32_t cols, int32_t rows,
    const char *cwd,
    const char *const *env_set_keys, const char *const *env_set_vals, int32_t env_set_count,
    const char *const *env_unset_keys, int32_t env_unset_count,
    int32_t clear_env, int32_t kill_group_on_reap,
    char *err_buf, int32_t err_cap) {

    ensure_init();
    if (!argv || argc <= 0) {
        set_err(err_buf, err_cap, BADARG, "argv must not be empty");
        return 0;
    }
    if (cols <= 0 || rows <= 0 || cols > 32767 || rows > 32767) {
        set_err(err_buf, err_cap, BADARG, "pty cols and rows must be > 0");
        return 0;
    }
    if (!g_create_conpty || !g_resize_conpty || !g_close_conpty) {
        set_err(err_buf, err_cap, PION_IOERR_UNSUPPORTED, "Windows ConPTY API is unavailable on this OS version");
        return 0;
    }

    WCHAR *app_name = NULL, *cmd_line = NULL, *env_block = NULL;
    if (!prepare_win_launch(argv, argc, env_set_keys, env_set_vals, env_set_count,
                            env_unset_keys, env_unset_count, clear_env,
                            &app_name, &cmd_line, &env_block, err_buf, err_cap)) {
        return 0;
    }

    WCHAR *wcwd = NULL;
    if (!cwd_to_wide(cwd, &wcwd, err_buf, err_cap)) {
        free(app_name); free(cmd_line); free(env_block);
        return 0;
    }

    HANDLE job = create_kill_job();
    DWORD job_err = job ? 0 : GetLastError();
    if (!job && kill_group_on_reap) {
        free(wcwd); free(app_name); free(cmd_line); free(env_block);
        set_win_err(err_buf, err_cap,
                    "kill_group_on_reap: the child could not be put in a Job Object",
                    job_err ? job_err : ERROR_NOT_SUPPORTED);
        return 0;
    }

    HANDLE pty_in_rd = NULL, pty_in_wr = NULL;
    HANDLE pty_out_rd = NULL, pty_out_wr = NULL;
    /* Input: our write end is an overlapped named pipe (pty_write_timeout
     * waits on it and cancels), ConPTY's read end an ordinary synchronous
     * handle, as for a child_spawn child's stdin. */
    int piped = create_overlapped_write_pipe(&pty_in_wr, &pty_in_rd, err_buf, err_cap);
    if (!piped || !create_overlapped_read_pipe(&pty_out_rd, &pty_out_wr, err_buf, err_cap)) {
        if (job) CloseHandle(job);
        if (pty_in_rd) CloseHandle(pty_in_rd); if (pty_in_wr) CloseHandle(pty_in_wr);
        if (pty_out_rd) CloseHandle(pty_out_rd); if (pty_out_wr) CloseHandle(pty_out_wr);
        free(wcwd); free(app_name); free(cmd_line); free(env_block);
        return 0;
    }

    COORD size;
    size.X = (SHORT)cols;
    size.Y = (SHORT)rows;
    PionHPCON hpc = NULL;
    HRESULT hr = g_create_conpty(size, pty_in_rd, pty_out_wr, 0, &hpc);
    if (FAILED(hr) || !hpc) {
        if (job) CloseHandle(job);
        CloseHandle(pty_in_rd); CloseHandle(pty_out_wr);
        CloseHandle(pty_in_wr); CloseHandle(pty_out_rd);
        free(wcwd); free(app_name); free(cmd_line); free(env_block);
        set_errf(err_buf, err_cap, PION_IOERR_OTHER, (int64_t)(uint32_t)hr, "CreatePseudoConsole failed (hr=0x%08lx)", (unsigned long)hr);
        return 0;
    }

    /* Explicitly clear inherited std handles when spawning under ConPTY so a
     * parent with redirected pipes (e.g., CI runners / daemons) cannot leak
     * non-console stdio handles into the child and bypass the pseudo-console.
     * Bind the child atomically into `job` via PROC_THREAD_ATTRIBUTE_JOB_LIST
     * alongside PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE. Also clear an inherited
     * IgnoreCtrlC flag for the ConPTY child alone (reset_ctrl_c = 1) and
     * restore the caller's policy before unlocking the shared spawn lock so
     * \x03 interrupts foreground commands as on POSIX PTYs. */
    const HANDLE null_std[3] = {NULL, NULL, NULL};
    PROCESS_INFORMATION pi;
    memset(&pi, 0, sizeof(pi));
    int attr_failed = 0, job_failed = 0, job_bind_mode = PION_JOB_BIND_NONE;
    DWORD ce = 0;
    int ok = win_create_process_with_job(
        app_name, cmd_line, NULL, 0, hpc, null_std, 1,
        CREATE_UNICODE_ENVIRONMENT, env_block, wcwd,
        &job, kill_group_on_reap != 0, 1, &pi, &job_bind_mode, &attr_failed, &job_failed, &ce);

    CloseHandle(pty_in_rd);
    CloseHandle(pty_out_wr);
    free(wcwd); free(app_name); free(cmd_line); free(env_block);

    if (!ok) {
        if (job) CloseHandle(job);
        CloseHandle(pty_in_wr); CloseHandle(pty_out_rd);
        g_close_conpty(hpc);
        if (attr_failed) {
            set_win_err(err_buf, err_cap, "ConPTY attribute list failed", ce);
        } else if (job_failed) {
            set_win_err(err_buf, err_cap,
                        "kill_group_on_reap: the child could not be put in a Job Object", ce);
        } else {
            set_win_err(err_buf, err_cap, "CreateProcessW (ConPTY) failed", ce);
        }
        return 0;
    }
    CloseHandle(pi.hThread);

    PionProc *p = (PionProc *)calloc(1, sizeof(PionProc));
    if (!p) {
        if (job) { TerminateJobObject(job, 137); CloseHandle(job); }
        else TerminateProcess(pi.hProcess, 137);
        CloseHandle(pi.hProcess);
        CloseHandle(pty_in_wr); CloseHandle(pty_out_rd);
        g_close_conpty(hpc);
        set_err(err_buf, err_cap, OOM, "out of memory");
        return 0;
    }
    InitializeCriticalSection(&p->cs);
    p->refcnt = 1;
    p->pid = pi.dwProcessId;
    p->h_proc = pi.hProcess;
    p->h_job = job;
    p->h_stdin = pty_in_wr;
    p->h_stdout = pty_out_rd;
    p->h_stderr = NULL;
    p->h_pty = hpc;
    p->is_pty = 1;
    p->kill_group_on_reap = kill_group_on_reap != 0;
    p->job_bind_mode = job_bind_mode;

    int64_t handle = slot_register(p);
    if (!handle) {
        if (job) { TerminateJobObject(job, 137); CloseHandle(job); }
        else TerminateProcess(pi.hProcess, 137);
        CloseHandle(pi.hProcess);
        CloseHandle(pty_in_wr); CloseHandle(pty_out_rd);
        g_close_conpty(hpc);
        DeleteCriticalSection(&p->cs);
        free(p);
        set_err(err_buf, err_cap, PION_IOERR_OTHER, "too many active child processes");
        return 0;
    }
    return handle;
}

int32_t pion_proc_pid(int64_t h) {
    PionProc *p = slot_acquire(h);
    if (!p) return -1;
    int32_t pid = (int32_t)p->pid;
    proc_release(p);
    return pid;
}

/* Under cs. Closing stdin must give the child EOF even while another
 * thread is waiting for its output or exit. */
static void finish_close(PionProc *p) {
    if (p->stdin_closed && !p->writers && p->h_stdin) {
        CloseHandle(p->h_stdin);
        p->h_stdin = NULL;
    }
    if (p->closed && !p->readers) {
        if (p->h_stdout) CloseHandle(p->h_stdout);
        if (p->h_stderr) CloseHandle(p->h_stderr);
        p->h_stdout = p->h_stderr = NULL;
    }
}

static void close_input(PionProc *p) {
    p->stdin_closed = 1;
    SetEvent(p->stdin_close_evt);
}

static void io_release(PionProc *p, int writing) {
    EnterCriticalSection(&p->cs);
    if (writing) p->writers--;
    else p->readers--;
    finish_close(p);
    LeaveCriticalSection(&p->cs);
    proc_release(p);
}

static DWORD wait_or_close(HANDLE operation, HANDLE cancel, DWORD ms) {
    HANDLE events[] = {operation, cancel};
    return WaitForMultipleObjects(2, events, FALSE, ms);
}

int32_t pion_proc_read(int64_t h, int32_t stream, uint8_t *buf, int32_t max_bytes,
                       int32_t timeout_ms, char *err_buf, int32_t err_cap) {
    if (!buf || max_bytes <= 0) {
        set_err(err_buf, err_cap, BADARG, "max_bytes must be > 0");
        return -2;
    }
    PionProc *p = slot_acquire(h);
    if (!p) {
        set_err(err_buf, err_cap, BADARG, "process handle is closed");
        return -2;
    }

    EnterCriticalSection(&p->cs);
    HANDLE fh = (p->is_pty || stream == 0) ? p->h_stdout : p->h_stderr;
    if (p->closed) fh = NULL;
    if (fh) p->readers++;
    LeaveCriticalSection(&p->cs);

    if (!fh) {
        proc_release(p);
        return 0;
    }

    HANDLE ev = CreateEventW(NULL, TRUE, FALSE, NULL);
    if (!ev) {
        set_win_err(err_buf, err_cap, "CreateEventW failed", GetLastError());
        io_release(p, 0);
        return -2;
    }

    OVERLAPPED ov;
    memset(&ov, 0, sizeof(ov));
    ov.hEvent = ev;

    DWORD nread = 0;
    BOOL ok = ReadFile(fh, buf, (DWORD)max_bytes, &nread, &ov);
    if (ok) {
        CloseHandle(ev);
        io_release(p, 0);
        return (int32_t)nread;
    }

    DWORD err = GetLastError();
    if (err == ERROR_BROKEN_PIPE || err == ERROR_HANDLE_EOF) {
        CloseHandle(ev);
        io_release(p, 0);
        return 0; /* EOF */
    }
    if (err != ERROR_IO_PENDING) {
        CloseHandle(ev);
        set_win_err(err_buf, err_cap, "ReadFile failed", err);
        io_release(p, 0);
        return -2;
    }

    DWORD wait_ms = (timeout_ms < 0) ? INFINITE : (DWORD)timeout_ms;
    DWORD wr = wait_or_close(ev, p->close_evt, wait_ms);
    if (wr != WAIT_OBJECT_0) {
        DWORD failure = GetLastError();
        CancelIoEx(fh, &ov);
        if (GetOverlappedResult(fh, &ov, &nread, TRUE)) {
            CloseHandle(ev);
            io_release(p, 0);
            return (int32_t)nread;
        }
        DWORD ce = GetLastError();
        CloseHandle(ev);
        io_release(p, 0);
        if (ce == ERROR_BROKEN_PIPE || ce == ERROR_HANDLE_EOF) return 0;
        if (wr == WAIT_OBJECT_0 + 1) return 0;
        if (wr == WAIT_TIMEOUT) return -1;
        set_win_err(err_buf, err_cap, "waiting for read failed", failure);
        return -2;
    }

    if (GetOverlappedResult(fh, &ov, &nread, FALSE)) {
        CloseHandle(ev);
        io_release(p, 0);
        return (int32_t)nread;
    }
    DWORD ge = GetLastError();
    CloseHandle(ev);
    io_release(p, 0);
    if (ge == ERROR_BROKEN_PIPE || ge == ERROR_HANDLE_EOF) return 0;
    set_win_err(err_buf, err_cap, "GetOverlappedResult failed", ge);
    return -2;
}

/* Writes to the child's stdin pipe or the ConPTY input (both our overlapped
 * named-pipe ends). `timeout_ms < 0` blocks until the write completes.
 * `timeout_ms >= 0` (PTY only) waits at most that long; past it the write is
 * cancelled (CancelIoEx) and GetOverlappedResult(..., TRUE) waits for the
 * kernel to give `ov` and `buf` back before anything is freed: bytes it took
 * before the cancel are returned as written, none is a `TimedOut` record.
 * -1 with a record in `err_buf` on error. */
int32_t pion_proc_write_timeout(int64_t h, const uint8_t *buf, int32_t len, int32_t timeout_ms,
                                char *err_buf, int32_t err_cap) {
    if (len < 0) { set_err(err_buf, err_cap, BADARG, "negative write length"); return -1; }
    if (len == 0) return 0;
    if (!buf) { set_err(err_buf, err_cap, BADARG, "null write buffer"); return -1; }

    PionProc *p = slot_acquire(h);
    if (!p) { set_err(err_buf, err_cap, BADARG, "process handle is closed"); return -1; }

    EnterCriticalSection(&p->cs);
    HANDLE fh = p->stdin_closed ? NULL : p->h_stdin;
    if (fh) p->writers++;
    int is_pty = p->is_pty;
    LeaveCriticalSection(&p->cs);

    if (!fh) {
        set_err(err_buf, err_cap, BADARG, is_pty ? "pty is closed" : "stdin is closed");
        proc_release(p);
        return -1;
    }
    if (timeout_ms >= 0 && !is_pty) {
        set_err(err_buf, err_cap, BADARG, "a write timeout is only for a PTY");
        io_release(p, 1);
        return -1;
    }
    DWORD written = 0;
    OVERLAPPED ov;
    memset(&ov, 0, sizeof(ov));
    ov.hEvent = CreateEventW(NULL, TRUE, FALSE, NULL);
    if (!ov.hEvent) {
        set_win_err(err_buf, err_cap, "CreateEventW failed", GetLastError());
        io_release(p, 1);
        return -1;
    }
    BOOL ok = WriteFile(fh, buf, (DWORD)len, &written, &ov);
    DWORD e = ok ? 0 : GetLastError();
    int timed_out = 0;
    if (!ok && e == ERROR_IO_PENDING) {
        DWORD wr = wait_or_close(ov.hEvent, p->stdin_close_evt,
                                 timeout_ms < 0 ? INFINITE : (DWORD)timeout_ms);
        DWORD failure = wr == WAIT_FAILED ? GetLastError() : ERROR_OPERATION_ABORTED;
        if (wr != WAIT_OBJECT_0) (void)CancelIoEx(fh, &ov);
        ok = GetOverlappedResult(fh, &ov, &written, TRUE);
        e = ok ? 0 : GetLastError();
        if (e == ERROR_OPERATION_ABORTED) {
            timed_out = wr == WAIT_TIMEOUT;
            e = failure;
        }
    }
    CloseHandle(ov.hEvent);
    if (!ok && written > 0) ok = TRUE; /* taken before the cancel */
    if (!ok) {
        if (timed_out) {
            set_errf(err_buf, err_cap, PION_IOERR_TIMED_OUT, 0, "pty write timed out after %d ms", (int)timeout_ms);
        } else {
            set_win_err(err_buf, err_cap, "WriteFile failed", e);
        }
        io_release(p, 1);
        return -1;
    }
    io_release(p, 1);
    return (int32_t)written;
}

int32_t pion_proc_write(int64_t h, const uint8_t *buf, int32_t len,
                        char *err_buf, int32_t err_cap) {
    return pion_proc_write_timeout(h, buf, len, -1, err_buf, err_cap);
}

void pion_proc_close_stdin(int64_t h) {
    PionProc *p = slot_acquire(h);
    if (!p) return;
    EnterCriticalSection(&p->cs);
    if (!p->is_pty) {
        close_input(p);
        finish_close(p);
    }
    LeaveCriticalSection(&p->cs);
    proc_release(p);
}

int32_t pion_proc_pty_resize(int64_t h, int32_t cols, int32_t rows,
                             char *err_buf, int32_t err_cap) {
    if (cols <= 0 || rows <= 0 || cols > 32767 || rows > 32767) {
        set_err(err_buf, err_cap, BADARG, "pty cols and rows must be > 0");
        return -1;
    }
    PionProc *p = slot_acquire(h);
    if (!p) { set_err(err_buf, err_cap, BADARG, "pty handle is closed"); return -1; }

    EnterCriticalSection(&p->cs);
    PionHPCON hpc = p->is_pty && !p->closed ? p->h_pty : NULL;
    LeaveCriticalSection(&p->cs);

    if (!hpc || !g_resize_conpty) {
        set_err(err_buf, err_cap, BADARG, "pty is closed");
        proc_release(p);
        return -1;
    }
    COORD sz;
    sz.X = (SHORT)cols;
    sz.Y = (SHORT)rows;
    HRESULT hr = g_resize_conpty(hpc, sz);
    proc_release(p);
    if (FAILED(hr)) {
        set_errf(err_buf, err_cap, PION_IOERR_OTHER, (int64_t)(uint32_t)hr, "ResizePseudoConsole failed (hr=0x%08lx)", (unsigned long)hr);
        return -1;
    }
    return 0;
}

int32_t pion_proc_wait(int64_t h, int32_t block, int32_t *out_kind, int32_t *out_code,
                       char *err_buf, int32_t err_cap) {
    PionProc *p = slot_acquire(h);
    if (!p) { set_err(err_buf, err_cap, BADARG, "process handle is closed"); return -1; }

    EnterCriticalSection(&p->cs);
    if (p->reaped) {
        if (out_kind) *out_kind = p->exit_kind;
        if (out_code) *out_code = p->exit_code;
        LeaveCriticalSection(&p->cs);
        proc_release(p);
        return 1;
    }
    HANDLE h_proc = p->h_proc;
    LeaveCriticalSection(&p->cs);

    DWORD wr = wait_or_close(h_proc, p->close_evt, block ? INFINITE : 0);
    if (wr == WAIT_OBJECT_0 + 1) {
        set_err(err_buf, err_cap, BADARG, "process handle is closed");
        proc_release(p);
        return -1;
    }
    if (wr == WAIT_TIMEOUT) {
        proc_release(p);
        return 0;
    }
    if (wr != WAIT_OBJECT_0) {
        set_win_err(err_buf, err_cap, "WaitForSingleObject failed", GetLastError());
        proc_release(p);
        return -1;
    }
    DWORD code = 0;
    if (!GetExitCodeProcess(h_proc, &code)) {
        set_win_err(err_buf, err_cap, "GetExitCodeProcess failed", GetLastError());
        proc_release(p);
        return -1;
    }
    EnterCriticalSection(&p->cs);
    record_exit(p, code);
    if (out_kind) *out_kind = p->exit_kind;
    if (out_code) *out_code = p->exit_code;
    LeaveCriticalSection(&p->cs);
    proc_release(p);
    return 1;
}

int32_t pion_proc_signal_tree(int64_t h, int32_t force, char *err_buf, int32_t err_cap) {
    (void)force;
    PionProc *p = slot_acquire(h);
    if (!p) return 0;

    EnterCriticalSection(&p->cs);
    int reaped = p->reaped;
    HANDLE h_job = p->h_job;
    HANDLE h_proc = p->h_proc;
    LeaveCriticalSection(&p->cs);

    if (reaped) {
        proc_release(p);
        return 0;
    }
    BOOL ok = h_job ? TerminateJobObject(h_job, 137) : TerminateProcess(h_proc, 137);
    if (!ok) {
        DWORD e = GetLastError();
        if (e != ERROR_ACCESS_DENIED) {
            set_win_err(err_buf, err_cap, "terminate process tree failed", e);
            proc_release(p);
            return -1;
        }
    }
    proc_release(p);
    return 0;
}

/* `child_signal_tree` on Windows: SIGTERM / SIGKILL end the whole tree
 * (the Job Object, else the process) with exit code 128 + sig; SIGINT is a
 * console Ctrl+Break to the child's process group, which needs
 * `new_process_group` and a console shared with the child; signal 0 checks
 * nothing (Ok); everything else is Unsupported. */
int32_t pion_proc_signal_tree_sig(int64_t h, int32_t sig, char *err_buf, int32_t err_cap) {
    PionProc *p = slot_acquire(h);
    if (!p) { set_err(err_buf, err_cap, BADARG, "process handle is closed"); return -1; }
    EnterCriticalSection(&p->cs);
    int reaped = p->reaped;
    int new_group = p->new_group;
    DWORD pid = p->pid;
    HANDLE h_job = p->h_job;
    HANDLE h_proc = p->h_proc;
    LeaveCriticalSection(&p->cs);
    int32_t rc = 0;
    if (sig == 9 || sig == 15) {
        if (!reaped) {
            BOOL ok = h_job ? TerminateJobObject(h_job, (UINT)(128 + sig)) : TerminateProcess(h_proc, (UINT)(128 + sig));
            DWORD e = ok ? 0 : GetLastError();
            if (!ok && e != ERROR_ACCESS_DENIED) {
                set_win_err(err_buf, err_cap, "terminate process tree failed", e);
                rc = -1;
            }
        }
    } else if (sig == 2) {
        if (!new_group) {
            set_err(err_buf, err_cap, PION_IOERR_UNSUPPORTED,
                    "SIGINT on Windows is a console Ctrl+Break to the child's process group: "
                    "start it with new_process_group");
            rc = -1;
        } else if (!reaped && !GenerateConsoleCtrlEvent(CTRL_BREAK_EVENT, pid)) {
            set_win_err(err_buf, err_cap, "GenerateConsoleCtrlEvent(CTRL_BREAK_EVENT) failed", GetLastError());
            rc = -1;
        }
    } else if (sig != 0) {
        set_errf(err_buf, err_cap, sig < 0 || sig > 64 ? BADARG : PION_IOERR_UNSUPPORTED, 0,
                 "signal %d is not supported on Windows (SIGINT, SIGTERM and SIGKILL are)", (int)sig);
        rc = -1;
    }
    proc_release(p);
    return rc;
}

void pion_proc_close(int64_t h) {
    ensure_init();
    uint64_t raw = (uint64_t)h;
    if (raw == 0) return;
    uint32_t idx1 = (uint32_t)(raw & 0xFFFFu);
    uint32_t gen = (uint32_t)((uint64_t)raw >> 16);
    if (idx1 == 0 || idx1 > PION_PROC_MAX_SLOTS) return;
    uint32_t idx = idx1 - 1u;

    EnterCriticalSection(&g_table_cs);
    PionProc *p = NULL;
    if (g_slots[idx].proc != NULL && g_slots[idx].gen == gen) {
        p = g_slots[idx].proc;
        g_slots[idx].proc = NULL;
        g_slots[idx].gen++;
        if (g_slots[idx].gen == 0) g_slots[idx].gen = 1;
    }
    LeaveCriticalSection(&g_table_cs);
    if (!p) return;

    EnterCriticalSection(&p->cs);
    p->closed = 1;
    SetEvent(p->close_evt);
    close_input(p);
    finish_close(p);
    LeaveCriticalSection(&p->cs);
    proc_release(p);
}

/* ---- exec_replace --------------------------------------------------------
 * Windows has no execve: run the program outside any Job Object of ours on
 * the caller's console and std handles, wait for it and exit with its code.
 * While it runs, console Ctrl+C / Ctrl+Break are left to the child (it gets
 * the same event; this process swallows it), the way Go and cargo do. A
 * handler routine (not SetConsoleCtrlHandler(NULL, TRUE), which children
 * would inherit) registered last runs first, ahead of any std/os handler. */
static BOOL WINAPI exec_ctrl_handler(DWORD type) {
    (void)type;
    return TRUE;
}

int32_t pion_proc_exec_replace(
    const char *const *argv, int32_t argc,
    const char *cwd,
    const char *const *env_set_keys, const char *const *env_set_vals, int32_t env_set_count,
    const char *const *env_unset_keys, int32_t env_unset_count,
    int32_t clear_env,
    int32_t flags,
    int32_t in_kind, const char *in_path,
    int32_t out_kind, const char *out_path,
    int32_t err_kind, const char *err_path,
    char *err_buf, int32_t err_cap) {

    const int32_t kinds[3] = {in_kind, out_kind, err_kind};
    const char *const paths[3] = {in_path, out_path, err_path};
    (void)fflush(NULL);
    pion_win_spawn_lock();
    BOOL handler = SetConsoleCtrlHandler(exec_ctrl_handler, TRUE);
    pion_win_spawn_unlock();
    PROCESS_INFORMATION pi;
    HANDLE parent[3];
    if (!win_launch(argv, argc, cwd, env_set_keys, env_set_vals, env_set_count,
                    env_unset_keys, env_unset_count, clear_env, flags, kinds, paths,
                    PION_LAUNCH_EXEC, 0, &pi, parent, NULL, NULL, err_buf, err_cap)) {
        if (handler) SetConsoleCtrlHandler(exec_ctrl_handler, FALSE);
        return -1;
    }
    CloseHandle(pi.hThread);
    DWORD code = 1;
    if (WaitForSingleObject(pi.hProcess, INFINITE) != WAIT_OBJECT_0 ||
        !GetExitCodeProcess(pi.hProcess, &code)) {
        code = 1;
    }
    CloseHandle(pi.hProcess);
    (void)fflush(NULL);
    ExitProcess((UINT)code);
    return -1; /* unreachable */
}

/* ---- Detached spawn ----------------------------------------------------
 * DETACHED_PROCESS (no console) | CREATE_NEW_PROCESS_GROUP, outside our
 * kill-on-close jobs (CREATE_BREAKAWAY_FROM_JOB when this process is in a
 * job; refused breakaway is an error), standard streams NUL unless
 * redirected, no other handle inherited. */
int32_t pion_proc_spawn_detached(
    const char *const *argv, int32_t argc,
    const char *cwd,
    const char *const *env_set_keys, const char *const *env_set_vals, int32_t env_set_count,
    const char *const *env_unset_keys, int32_t env_unset_count,
    int32_t clear_env,
    int32_t flags,
    int32_t in_kind, const char *in_path,
    int32_t out_kind, const char *out_path,
    int32_t err_kind, const char *err_path,
    char *err_buf, int32_t err_cap) {

    const int32_t kinds[3] = {in_kind, out_kind, err_kind};
    const char *const paths[3] = {in_path, out_path, err_path};
    PROCESS_INFORMATION pi;
    HANDLE parent[3];
    if (!win_launch(argv, argc, cwd, env_set_keys, env_set_vals, env_set_count,
                    env_unset_keys, env_unset_count, clear_env, flags, kinds, paths,
                    PION_LAUNCH_DETACHED, 0, &pi, parent, NULL, NULL, err_buf, err_cap)) {
        return -1;
    }
    CloseHandle(pi.hThread);
    CloseHandle(pi.hProcess);
    return (int32_t)pi.dwProcessId;
}

/* ---- PID operations ---------------------------------------------------- */

int32_t pion_proc_pid_signal(int32_t pid, int32_t sig, char *err_buf, int32_t err_cap) {
    if (pid <= 0) {
        set_err(err_buf, err_cap, BADARG, "pid must be > 0");
        return -1;
    }
    if (sig < 0 || sig > 64) {
        set_errf(err_buf, err_cap, BADARG, 0, "invalid signal %d", (int)sig);
        return -1;
    }
    if (sig != 15 && sig != 9) {
        set_errf(err_buf, err_cap, PION_IOERR_UNSUPPORTED, 0,
                 "signal %d is not supported on Windows (only SIGTERM and SIGKILL, both TerminateProcess)",
                 (int)sig);
        return -1;
    }
    HANDLE h = OpenProcess(PROCESS_TERMINATE, FALSE, (DWORD)pid);
    if (!h) {
        DWORD e = GetLastError();
        char ctx[64];
        snprintf(ctx, sizeof(ctx), "OpenProcess(%d) failed", (int)pid);
        /* ERROR_INVALID_PARAMETER: no process has this PID. */
        set_win_err_kind(err_buf, err_cap, e == ERROR_INVALID_PARAMETER ? PION_IOERR_NOT_FOUND : pion_ioerr_kind_from_win32(e), ctx, e);
        return -1;
    }
    BOOL ok = TerminateProcess(h, (UINT)(128 + sig));
    DWORD e = ok ? 0 : GetLastError();
    CloseHandle(h);
    if (!ok) {
        char ctx[64];
        snprintf(ctx, sizeof(ctx), "TerminateProcess(%d) failed", (int)pid);
        set_win_err(err_buf, err_cap, ctx, e);
        return -1;
    }
    return 0;
}

int32_t pion_proc_pgid_signal(int32_t pgid, int32_t sig, char *err_buf, int32_t err_cap) {
    if (pgid <= 0) {
        set_err(err_buf, err_cap, BADARG, "pgid must be > 0");
        return -1;
    }
    if (pgid == 1) {
        set_err(err_buf, err_cap, BADARG, "pgid 1 is rejected (POSIX kill(-1) would broadcast)");
        return -1;
    }
    if (sig < 0 || sig > 64) {
        set_errf(err_buf, err_cap, BADARG, 0, "invalid signal %d", (int)sig);
        return -1;
    }
    set_err(err_buf, err_cap, PION_IOERR_UNSUPPORTED,
            "pgid_signal is not supported on Windows (no POSIX process group ID)");
    return -1;
}

/* 1 when `pid` names a running process. Access denied (exists, not ours to
 * query) counts as alive; an exited process whose object is still held
 * open somewhere is dead. */
int32_t pion_proc_pid_alive(int32_t pid) {
    if (pid <= 0) return 0;
    HANDLE h = OpenProcess(SYNCHRONIZE, FALSE, (DWORD)pid);
    if (!h) return GetLastError() == ERROR_ACCESS_DENIED ? 1 : 0;
    DWORD w = WaitForSingleObject(h, 0);
    CloseHandle(h);
    return w == WAIT_TIMEOUT ? 1 : 0;
}

int32_t pion_proc_pid_wait_exit(int32_t pid, int32_t timeout_ms, char *err_buf, int32_t err_cap) {
    if (pid <= 0) {
        set_err(err_buf, err_cap, BADARG, "pid must be > 0");
        return -1;
    }
    /* Same contract as POSIX: gone -> 1, a 0 ms timeout only checks. */
    if (!pion_proc_pid_alive(pid)) return 1;
    if (timeout_ms == 0) return 0;
    HANDLE h = OpenProcess(SYNCHRONIZE, FALSE, (DWORD)pid);
    if (!h) {
        DWORD e = GetLastError();
        if (e == ERROR_INVALID_PARAMETER) return 1; /* exited meanwhile */
        if (e != ERROR_ACCESS_DENIED) {
            char ctx[64];
            snprintf(ctx, sizeof(ctx), "OpenProcess(%d) failed", (int)pid);
            set_win_err(err_buf, err_cap, ctx, e);
            return -1;
        }
        /* Not ours to wait on (e.g. a protected process): poll its
         * existence, as POSIX does without a kernel notification. */
        ULONGLONG deadline = GetTickCount64() + (ULONGLONG)(timeout_ms > 0 ? timeout_ms : 0);
        DWORD nap = 1;
        for (;;) {
            if (timeout_ms > 0) {
                ULONGLONG now = GetTickCount64();
                if (now >= deadline) return 0;
                if ((ULONGLONG)nap > deadline - now) nap = (DWORD)(deadline - now);
            }
            Sleep(nap);
            if (!pion_proc_pid_alive(pid)) return 1;
            if (nap < 20) nap *= 2;
        }
    }
    DWORD w = WaitForSingleObject(h, timeout_ms < 0 ? INFINITE : (DWORD)timeout_ms);
    DWORD e = GetLastError();
    CloseHandle(h);
    if (w == WAIT_OBJECT_0) return 1;
    if (w == WAIT_TIMEOUT) return 0;
    set_win_err(err_buf, err_cap, "WaitForSingleObject failed", e);
    return -1;
}

int32_t pion_proc_parent_pid(void) {
    DWORD self = GetCurrentProcessId();
    HANDLE snap = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
    if (snap == INVALID_HANDLE_VALUE) return 0;
    PROCESSENTRY32W pe;
    memset(&pe, 0, sizeof(pe));
    pe.dwSize = sizeof(pe);
    DWORD ppid = 0;
    if (Process32FirstW(snap, &pe)) {
        do {
            if (pe.th32ProcessID == self) {
                ppid = pe.th32ParentProcessID;
                break;
            }
        } while (Process32NextW(snap, &pe));
    }
    CloseHandle(snap);
    return (int32_t)ppid;
}

/* ---- look_path ----------------------------------------------------------
 * The file `spawn` would run for `name` under the current PATH / PATHEXT
 * (each PATH directory tries the PATHEXT extensions before the bare name,
 * so `npm` resolves to `npm.cmd` next to an extensionless POSIX `npm`
 * script), as an absolute UTF-8 path. The result must carry a PATHEXT
 * extension: CreateProcessW cannot run anything else. */
static WCHAR *get_env_wide(const WCHAR *key) {
    DWORD n = GetEnvironmentVariableW(key, NULL, 0);
    if (n == 0) return NULL;
    WCHAR *v = (WCHAR *)malloc((size_t)n * sizeof(WCHAR));
    if (!v) return NULL;
    DWORD m = GetEnvironmentVariableW(key, v, n);
    if (m == 0 || m >= n) {
        free(v);
        return NULL;
    }
    return v;
}

char *pion_proc_look_path(const char *name, int32_t name_len, char *err_buf, int32_t err_cap) {
    ensure_init();
    if (!name || name_len <= 0 || strlen(name) != (size_t)name_len) {
        set_err(err_buf, err_cap, BADARG, "look_path: name must be non-empty and NUL-free");
        return NULL;
    }
    WCHAR *wname = utf8_to_wide_strict(name);
    if (!wname) {
        set_err(err_buf, err_cap, BADARG, "look_path: name is not valid UTF-8");
        return NULL;
    }
    WCHAR *path_env = get_env_wide(L"PATH");
    WCHAR *pathext_env = get_env_wide(L"PATHEXT");
    const WCHAR *exts = (pathext_env && pathext_env[0] != L'\0') ? pathext_env : L".COM;.EXE;.BAT;.CMD";
    WCHAR *resolved = resolve_win_program(wname, path_env, pathext_env);
    char *out = NULL;
    if (!resolved) {
        report_unresolved(wname, name, path_env, err_buf, err_cap);
    } else if (!win_prog_ends_with_pathext(resolved, exts)) {
        set_errf(err_buf, err_cap, PION_IOERR_PERMISSION_DENIED, ERROR_ACCESS_DENIED,
                 "look_path: %s: not executable (extension not in PATHEXT)", name);
    } else {
        DWORD need = GetFullPathNameW(resolved, 0, NULL, NULL);
        WCHAR *full = need ? (WCHAR *)malloc((size_t)need * sizeof(WCHAR)) : NULL;
        if (full && GetFullPathNameW(resolved, need, full, NULL) > 0) {
            out = wide_to_utf8(full);
        }
        if (!out) set_win_err(err_buf, err_cap, "look_path: GetFullPathNameW failed", GetLastError());
        free(full);
    }
    free(resolved);
    free(path_env);
    free(pathext_env);
    free(wname);
    return out;
}

/* Test hooks (not part of the Pion API). `_set_sigint_ignored`: set this
 * process's IgnoreCtrlC policy via SetConsoleCtrlHandler(NULL, ...) and
 * return whether it was ignored before (-1 on error). `_ignores_ctrl_c`:
 * read-only probe of ConsoleFlags bit 0. `_has_console`: 1 if attached to a
 * console (GetConsoleCP() != 0), 0 otherwise. `_job_query`: what = 0, the
 * BasicLimitInformation.LimitFlags of a child's Job Object; what = 1, the
 * number of processes running in it; what = 2, the PID of a process in it
 * other than the child itself (0 when there is none yet) (-1 without a job);
 * what = 3, how the child was bound to its Job Object (0 = none, 1 = atomic
 * PROC_THREAD_ATTRIBUTE_JOB_LIST, 2 = CREATE_SUSPENDED +
 * AssignProcessToJobObject). */
int32_t pion_proc_test_set_sigint_ignored(int32_t ignore) {
    ensure_init();
    pion_win_spawn_lock();
    int32_t was = win_current_ignores_ctrl_c();
    BOOL ok = SetConsoleCtrlHandler(NULL, ignore ? TRUE : FALSE);
    pion_win_spawn_unlock();
    return ok ? was : -1;
}

int32_t pion_proc_test_ignores_ctrl_c(void) {
    ensure_init();
    pion_win_spawn_lock();
    int32_t ignores = win_current_ignores_ctrl_c();
    pion_win_spawn_unlock();
    return ignores;
}

int32_t pion_proc_test_has_console(void) {
    return GetConsoleCP() != 0 ? 1 : 0;
}

int32_t pion_proc_test_free_console(void) {
    InterlockedExchange(&g_private_console_ok, 0);
    return FreeConsole() ? 0 : -1;
}

int32_t pion_proc_test_alloc_private_console(void) {
    InterlockedExchange(&g_private_console_ok, 0);
    if (!FreeConsole()) return -1;
    if (!AllocConsole()) return -1;
    InterlockedExchange(&g_private_console_ok, 1);
    return 0;
}

int32_t pion_proc_test_send_ctrl_c_self(void) {
    if (InterlockedCompareExchange(&g_private_console_ok, 1, 1) != 1) return -1;
    return GenerateConsoleCtrlEvent(CTRL_C_EVENT, 0) ? 0 : -1;
}

int32_t pion_proc_test_ctrlc_pause_arm(void) {
    if (!g_test_ctrlc_entered) {
        g_test_ctrlc_entered = CreateEventW(NULL, TRUE, FALSE, NULL);
        if (!g_test_ctrlc_entered) return -1;
    } else {
        ResetEvent(g_test_ctrlc_entered);
    }
    if (!g_test_ctrlc_release) {
        g_test_ctrlc_release = CreateEventW(NULL, TRUE, FALSE, NULL);
        if (!g_test_ctrlc_release) return -1;
    } else {
        ResetEvent(g_test_ctrlc_release);
    }
    if (!g_test_ctrlc_guard_hit) {
        g_test_ctrlc_guard_hit = CreateEventW(NULL, TRUE, FALSE, NULL);
        if (!g_test_ctrlc_guard_hit) return -1;
    } else {
        ResetEvent(g_test_ctrlc_guard_hit);
    }
    InterlockedExchange(&g_test_ctrlc_wait_ok, 0);
    InterlockedExchange(&g_test_ctrlc_guard_armed, 1);
    InterlockedExchange(&g_test_ctrlc_arm, 1);
    return 0;
}

int32_t pion_proc_test_ctrlc_pause_wait(int32_t timeout_ms) {
    if (!g_test_ctrlc_entered) return -1;
    DWORD wr = WaitForSingleObject(g_test_ctrlc_entered, timeout_ms < 0 ? INFINITE : (DWORD)timeout_ms);
    if (wr == WAIT_OBJECT_0) return 1;
    if (wr == WAIT_TIMEOUT) return 0;
    return -1;
}

int32_t pion_proc_test_ctrlc_guard_wait(int32_t timeout_ms) {
    if (!g_test_ctrlc_guard_hit) return -1;
    DWORD wr = WaitForSingleObject(g_test_ctrlc_guard_hit, timeout_ms < 0 ? INFINITE : (DWORD)timeout_ms);
    if (wr == WAIT_OBJECT_0) return 1;
    if (wr == WAIT_TIMEOUT) return 0;
    return -1;
}

int32_t pion_proc_test_ctrlc_pause_wait_ok(void) {
    return (int32_t)InterlockedCompareExchange(&g_test_ctrlc_wait_ok, 0, 0);
}

int32_t pion_proc_test_ctrlc_pause_release(void) {
    if (!g_test_ctrlc_release) return -1;
    return SetEvent(g_test_ctrlc_release) ? 0 : -1;
}

int32_t pion_proc_test_ctrlc_pause_cleanup(void) {
    InterlockedExchange(&g_test_ctrlc_arm, 0);
    InterlockedExchange(&g_test_ctrlc_guard_armed, 0);
    if (g_test_ctrlc_release) {
        (void)SetEvent(g_test_ctrlc_release);
        CloseHandle(g_test_ctrlc_release);
        g_test_ctrlc_release = NULL;
    }
    if (g_test_ctrlc_entered) {
        CloseHandle(g_test_ctrlc_entered);
        g_test_ctrlc_entered = NULL;
    }
    if (g_test_ctrlc_guard_hit) {
        CloseHandle(g_test_ctrlc_guard_hit);
        g_test_ctrlc_guard_hit = NULL;
    }
    return 0;
}

/* Test hook: wait for a read to hold its stream before closing. */
int32_t pion_proc_test_reading(int64_t h) {
    PionProc *p = slot_acquire(h);
    if (!p) return 0;
    EnterCriticalSection(&p->cs);
    int reading = p->readers != 0;
    LeaveCriticalSection(&p->cs);
    proc_release(p);
    return reading;
}

int32_t pion_proc_test_job_query(int64_t h, int32_t what) {
    PionProc *p = slot_acquire(h);
    if (!p) return -1;
    EnterCriticalSection(&p->cs);
    HANDLE job = p->h_job;
    int bind_mode = p->job_bind_mode;
    LeaveCriticalSection(&p->cs);
    int32_t out = -1;
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION info;
    JOBOBJECT_BASIC_ACCOUNTING_INFORMATION acct;
    memset(&info, 0, sizeof(info));
    memset(&acct, 0, sizeof(acct));
    if (what == 3) {
        out = (int32_t)bind_mode;
    } else if (!job) {
    } else if (what == 0 && QueryInformationJobObject(job, JobObjectExtendedLimitInformation, &info, sizeof(info), NULL)) {
        out = (int32_t)info.BasicLimitInformation.LimitFlags;
    } else if (what == 1 && QueryInformationJobObject(job, JobObjectBasicAccountingInformation, &acct, sizeof(acct), NULL)) {
        out = (int32_t)acct.ActiveProcesses;
    } else if (what == 2) {
        struct {
            JOBOBJECT_BASIC_PROCESS_ID_LIST list;
            ULONG_PTR more[63];
        } ids;
        memset(&ids, 0, sizeof(ids));
        ids.list.NumberOfAssignedProcesses = 64;
        if (QueryInformationJobObject(job, JobObjectBasicProcessIdList, &ids, sizeof(ids), NULL)) {
            out = 0;
            for (DWORD i = 0; i < ids.list.NumberOfProcessIdsInList; i++) {
                DWORD id = (DWORD)ids.list.ProcessIdList[i];
                if (id != p->pid) {
                    out = (int32_t)id;
                    break;
                }
            }
        }
    }
    proc_release(p);
    return out;
}

/* Test hook (not part of the Pion API): POSIX only (-1 here). */
int32_t pion_proc_test_close_fd(int32_t fd) {
    (void)fd;
    return -1;
}

/* Test hooks (not part of the Pion API): POSIX signal dispositions (-1 here). */
int32_t pion_proc_test_sig_disposition(int32_t sig) {
    (void)sig;
    return -1;
}

int32_t pion_proc_test_sig_ignore(int32_t sig) {
    (void)sig;
    return -1;
}

int32_t pion_proc_test_sig_default(int32_t sig) {
    (void)sig;
    return -1;
}

int64_t pion_proc_test_sig_mask(void) {
    return -1;
}

int32_t pion_proc_test_sig_block(int32_t sig) {
    (void)sig;
    return -1;
}

/* Test hook (not part of the Pion API): no zombies on Windows. */
int32_t pion_proc_test_unreaped(void) {
    return 0;
}

/* Test hooks (not part of the Pion API): POSIX only (-1 here). */
int32_t pion_proc_test_fail_setpgid(int32_t on) {
    (void)on;
    return -1;
}

int32_t pion_proc_test_last_failed_pid(void) {
    return -1;
}

/* Test hook (not part of the Pion API): no process groups to report. */
int32_t pion_proc_test_getpgid(void) {
    return -1;
}

/* `pion_proc_communicate`: the contract (arguments, `slots`, return codes 1 /
 * 0 timeout / -2 too large / -1 error) is spelled out in proc_posix.c and is
 * the same here. Windows: at the deadline, operations that already completed
 * are collected before the rest are cancelled, then each open output stream
 * that `PeekNamedPipe` shows data in gets one more read; `max_bytes` is
 * checked after each completed 64 KiB read (at most one buffer past the
 * limit). Every completion goes through `comm_finish`. Shaped like
 * the POSIX loop: stdin (an overlapped named pipe, see
 * `create_overlapped_write_pipe`), stdout and stderr are overlapped handles;
 * each round starts at most one operation per stream, then waits on the
 * pending ones together, and every round checks the deadline. No helper
 * thread, nothing ever waits without a bound, and a stream that keeps
 * completing immediately cannot starve the others or the deadline. */
static void comm_close_stdin(PionProc *p) {
    EnterCriticalSection(&p->cs);
    p->writers--;
    close_input(p);
    finish_close(p);
    LeaveCriticalSection(&p->cs);
}

static int comm_append(uint8_t **data, size_t *len, size_t *cap, const uint8_t *src, size_t n) {
    if (n > SIZE_MAX - *len) return 0;
    if (*len + n > *cap) {
        size_t ncap = *cap ? *cap : 65536;
        while (ncap < *len + n) {
            if (ncap > SIZE_MAX / 2) return 0;
            ncap *= 2;
        }
        uint8_t *nd = (uint8_t *)realloc(*data, ncap);
        if (!nd) return 0;
        *data = nd;
        *cap = ncap;
    }
    memcpy(*data + *len, src, n);
    *len += n;
    return 1;
}

#define PION_PROC_COMM_TIMEOUT 0
#define PION_PROC_COMM_TOO_LARGE (-2)

static void comm_too_large(char *err_buf, int32_t err_cap, int stream, int64_t max_bytes) {
    set_errf(err_buf, err_cap, PION_IOERR_FILE_TOO_LARGE, 0, "child %s exceeded the %lld-byte limit",
             stream == 0 ? "stdout" : "stderr", (long long)max_bytes);
}

/* State of one `pion_proc_communicate` call. Streams: 0 stdout, 1 stderr
 * (reads), 2 stdin (writes). */
typedef struct {
    PionProc *p;
    HANDLE fh[3];
    OVERLAPPED ov[3];
    HANDLE ev[3];
    uint8_t *chunk[2];
    uint8_t *data[2];
    size_t len[2], cap[2];
    int done[3], pending[3];
    const uint8_t *in;
    int64_t in_len, off, max_bytes;
    int rc, too_large;
    char *err_buf;
    int32_t err_cap;
} PionComm;

/* The one place a finished operation is accounted, however it finished
 * (at once, after a wait, or collected after a cancel): `ok`/`got`/`err` as
 * from ReadFile / WriteFile / GetOverlappedResult. Appends read data, marks
 * EOF (0 bytes or a broken pipe), counts stdin bytes and closes stdin when
 * all is written or refused, applies `max_bytes` (1 or timeout -> too
 * large), and turns failures and out-of-memory into -1. */
static void comm_finish(PionComm *c, int s, BOOL ok, DWORD got, DWORD err) {
    int broken = !ok && (err == ERROR_BROKEN_PIPE || err == ERROR_HANDLE_EOF || err == ERROR_NO_DATA);
    if (!ok && !broken && err != ERROR_OPERATION_ABORTED) {
        if (c->rc != -1) {
            set_win_err(c->err_buf, c->err_cap, s == 2 ? "WriteFile failed" : "ReadFile failed", err);
            c->rc = -1;
        }
        return;
    }
    if (s == 2) {
        c->off += (int64_t)got;
        if (broken || c->off >= c->in_len) {
            comm_close_stdin(c->p); /* all written, or the child closed stdin */
            c->done[2] = 1;
        }
        return;
    }
    if (got > 0) {
        if (!comm_append(&c->data[s], &c->len[s], &c->cap[s], c->chunk[s], got)) {
            if (c->rc != -1) {
                set_err(c->err_buf, c->err_cap, OOM, "out of memory");
                c->rc = -1;
            }
            return;
        }
        if (c->max_bytes >= 0 && (int64_t)c->len[s] > c->max_bytes &&
            (c->rc == 1 || c->rc == PION_PROC_COMM_TIMEOUT)) {
            c->too_large = s;
            c->rc = PION_PROC_COMM_TOO_LARGE;
        }
    } else if (ok || broken) {
        c->done[s] = 1; /* EOF (a 0-byte read counts as one) */
    }
}

/* Starts one operation on stream `s`; a synchronous completion is finished
 * right away. Returns 1 when it completed at once, 0 when pending. */
static int comm_start(PionComm *c, int s) {
    memset(&c->ov[s], 0, sizeof(c->ov[s]));
    ResetEvent(c->ev[s]);
    c->ov[s].hEvent = c->ev[s];
    DWORD got = 0;
    BOOL ok;
    if (s < 2) {
        ok = ReadFile(c->fh[s], c->chunk[s], 65536, &got, &c->ov[s]);
    } else {
        int64_t left = c->in_len - c->off;
        DWORD want = left > 65536 ? 65536 : (DWORD)left;
        ok = WriteFile(c->fh[2], c->in + c->off, want, &got, &c->ov[s]);
    }
    DWORD e = ok ? 0 : GetLastError();
    if (!ok && e == ERROR_IO_PENDING) {
        c->pending[s] = 1;
        return 0;
    }
    comm_finish(c, s, ok, got, e);
    return 1;
}

/* Finishes the pending operation of stream `s`; `wait`: block until it is
 * done (used after CancelIoEx, where it completes at once). */
static void comm_collect(PionComm *c, int s, BOOL wait) {
    DWORD got = 0;
    BOOL ok = GetOverlappedResult(c->fh[s], &c->ov[s], &got, wait);
    DWORD e = ok ? 0 : GetLastError();
    c->pending[s] = 0;
    comm_finish(c, s, ok, got, e);
}

int32_t pion_proc_communicate(int64_t h, const uint8_t *in, int64_t in_len, int32_t timeout_ms,
                              int64_t max_bytes, void *slots, char *err_buf, int32_t err_cap) {
    if (!slots || in_len < 0 || (in_len > 0 && !in)) {
        set_err(err_buf, err_cap, BADARG, "invalid communicate arguments");
        return -1;
    }
    memset(slots, 0, 40);
    PionProc *p = slot_acquire(h);
    if (!p) {
        set_err(err_buf, err_cap, BADARG, "process handle is closed");
        return -1;
    }
    PionComm c;
    memset(&c, 0, sizeof(c));
    c.p = p;
    c.in = in;
    c.in_len = in_len;
    c.max_bytes = max_bytes;
    c.rc = 1;
    c.too_large = -1;
    c.err_buf = err_buf;
    c.err_cap = err_cap;
    EnterCriticalSection(&p->cs);
    int is_pty = p->is_pty;
    c.fh[0] = p->h_stdout;
    c.fh[1] = p->h_stderr;
    c.fh[2] = p->stdin_closed ? NULL : p->h_stdin;
    /* kill_group_on_reap: the process handle joins the wait; once it is
     * signalled the exit is recorded (record_exit ends the rest of the Job
     * Object, which closes the pipe ends its members held) and the outputs
     * are read on to EOF (see proc_posix.c). */
    HANDLE watch_proc = (p->kill_group_on_reap && !p->reaped) ? p->h_proc : NULL;
    if (is_pty || p->closed) {
        LeaveCriticalSection(&p->cs);
        set_err(err_buf, err_cap, BADARG, is_pty ? "communicate does not apply to a PTY child" : "process handle is closed");
        proc_release(p);
        return -1;
    }
    p->readers++;
    if (c.fh[2]) p->writers++;
    LeaveCriticalSection(&p->cs);
    for (int s = 0; s < 3; s++) c.done[s] = c.fh[s] == NULL;
    if (!c.done[2] && in_len == 0) {
        comm_close_stdin(p);
        c.done[2] = 1;
    }
    ULONGLONG deadline = timeout_ms >= 0 ? GetTickCount64() + (ULONGLONG)timeout_ms : 0;
    for (int s = 0; s < 3 && c.rc == 1; s++) {
        if (s < 2) {
            c.chunk[s] = (uint8_t *)malloc(65536);
            if (!c.chunk[s]) {
                set_err(err_buf, err_cap, OOM, "out of memory");
                c.rc = -1;
            }
        }
        if (c.rc == 1) {
            c.ev[s] = CreateEventW(NULL, TRUE, FALSE, NULL);
            if (!c.ev[s]) {
                set_win_err(err_buf, err_cap, "CreateEventW failed", GetLastError());
                c.rc = -1;
            }
        }
    }
    while (c.rc == 1 && (!c.done[0] || !c.done[1] || !c.done[2])) {
        if (WaitForSingleObject(p->close_evt, 0) == WAIT_OBJECT_0 ||
            (!c.done[2] && WaitForSingleObject(p->stdin_close_evt, 0) == WAIT_OBJECT_0)) {
            set_err(err_buf, err_cap, BADARG, "process stream closed");
            c.rc = -1;
            break;
        }
        if (timeout_ms >= 0 && GetTickCount64() >= deadline) {
            c.rc = PION_PROC_COMM_TIMEOUT;
            break;
        }
        /* kill_group_on_reap: look at the process handle every round, not
         * only when the wait below returns it: reads that complete at once,
         * or a stream that is ready every time (WaitForMultipleObjects
         * reports the lowest ready index, and the handle comes last), would
         * otherwise put the exit off for as long as a grandchild writes. */
        if (watch_proc && WaitForSingleObject(watch_proc, 0) == WAIT_OBJECT_0) {
            DWORD code = 0;
            if (GetExitCodeProcess(watch_proc, &code)) {
                EnterCriticalSection(&p->cs);
                record_exit(p, code);
                LeaveCriticalSection(&p->cs);
            }
            watch_proc = NULL;
        }
        /* At most one new operation per idle stream this round. */
        int progressed = 0;
        for (int s = 0; s < 3 && c.rc == 1; s++) {
            if (!c.done[s] && !c.pending[s]) progressed |= comm_start(&c, s);
        }
        if (c.rc != 1) break;
        HANDLE waits[6];
        int map[6];
        DWORD nw = 0;
        for (int s = 0; s < 3; s++) {
            if (c.pending[s]) {
                waits[nw] = c.ev[s];
                map[nw++] = s;
            }
        }
        if (nw == 0) continue;
        if (watch_proc) {
            waits[nw] = watch_proc;
            map[nw++] = 3;
        }
        waits[nw] = p->close_evt;
        map[nw++] = 4;
        if (!c.done[2]) {
            waits[nw] = p->stdin_close_evt;
            map[nw++] = 4;
        }
        /* After immediate progress only collect what has already completed
         * (0 ms), so a stream that keeps completing at once never keeps
         * another's finished operation waiting; otherwise wait. */
        DWORD wait_ms = INFINITE;
        if (progressed) {
            wait_ms = 0;
        } else if (timeout_ms >= 0) {
            ULONGLONG now = GetTickCount64();
            if (now >= deadline) {
                c.rc = PION_PROC_COMM_TIMEOUT;
                break;
            }
            ULONGLONG left = deadline - now;
            wait_ms = left > 0x7ffffffeULL ? 0x7ffffffeUL : (DWORD)left;
        }
        DWORD w = WaitForMultipleObjects(nw, waits, FALSE, wait_ms);
        if (w == WAIT_TIMEOUT) {
            if (progressed) continue;
            c.rc = PION_PROC_COMM_TIMEOUT;
            break;
        }
        if (w >= WAIT_OBJECT_0 + nw) {
            set_win_err(err_buf, err_cap, "WaitForMultipleObjects failed", GetLastError());
            c.rc = -1;
            break;
        }
        if (map[w - WAIT_OBJECT_0] == 4) {
            set_err(err_buf, err_cap, BADARG, "process stream closed");
            c.rc = -1;
            break;
        }
        if (map[w - WAIT_OBJECT_0] == 3) {
            DWORD code = 0;
            if (GetExitCodeProcess(watch_proc, &code)) {
                EnterCriticalSection(&p->cs);
                record_exit(p, code);
                LeaveCriticalSection(&p->cs);
            }
            watch_proc = NULL;
            continue;
        }
        comm_collect(&c, map[w - WAIT_OBJECT_0], FALSE);
    }
    /* Operations still in flight: one that already completed is collected as
     * is, the others are cancelled (a cancelled pipe operation completes at
     * once) and whatever they moved is kept. */
    for (int s = 0; s < 3; s++) {
        if (!c.pending[s]) continue;
        if (!HasOverlappedIoCompleted(&c.ov[s])) CancelIoEx(c.fh[s], &c.ov[s]);
        comm_collect(&c, s, TRUE);
    }
    if (c.rc == PION_PROC_COMM_TIMEOUT || c.rc == PION_PROC_COMM_TOO_LARGE) {
        /* What is already in the pipes: one read per open output stream that
         * PeekNamedPipe says has data (completes at once; cancelled if not);
         * after an overflow, of the other stream only (see proc_posix.c). */
        for (int s = 0; s < 2 && c.rc != -1; s++) {
            DWORD avail = 0;
            if (c.rc == PION_PROC_COMM_TOO_LARGE && s == c.too_large) continue;
            if (c.done[s] || !PeekNamedPipe(c.fh[s], NULL, 0, NULL, &avail, NULL) || avail == 0) continue;
            if (!comm_start(&c, s)) {
                if (!HasOverlappedIoCompleted(&c.ov[s])) CancelIoEx(c.fh[s], &c.ov[s]);
                comm_collect(&c, s, TRUE);
            }
        }
    }
    for (int s = 0; s < 3; s++) {
        if (s < 2) free(c.chunk[s]);
        if (c.ev[s]) CloseHandle(c.ev[s]);
    }
    if (!c.done[2]) comm_close_stdin(p);
    io_release(p, 0);
    memcpy((uint8_t *)slots + 32, &c.off, 8);
    if (c.rc == -1) {
        free(c.data[0]);
        free(c.data[1]);
        return -1;
    }
    if (c.rc == PION_PROC_COMM_TOO_LARGE) comm_too_large(err_buf, err_cap, c.too_large, max_bytes);
    for (int s = 0; s < 2; s++) {
        if (c.len[s] == 0) { /* empty output: NULL, as the contract says */
            free(c.data[s]);
            c.data[s] = NULL;
        }
    }
    int64_t l0 = (int64_t)c.len[0], l1 = (int64_t)c.len[1];
    memcpy((uint8_t *)slots, &c.data[0], sizeof(void *));
    memcpy((uint8_t *)slots + 8, &l0, 8);
    memcpy((uint8_t *)slots + 16, &c.data[1], sizeof(void *));
    memcpy((uint8_t *)slots + 24, &l1, 8);
    return c.rc;
}

void pion_proc_free_buf(void *buf) {
    free(buf);
}

/* ---- Waiting for our own child with a timeout (see the POSIX file) ---- */
int32_t pion_proc_wait_timeout(int64_t h, int32_t timeout_ms, int32_t *out_kind, int32_t *out_code,
                               char *err_buf, int32_t err_cap) {
    PionProc *p = slot_acquire(h);
    if (!p) { set_err(err_buf, err_cap, BADARG, "process handle is closed"); return -1; }
    EnterCriticalSection(&p->cs);
    int reaped = p->reaped;
    HANDLE h_proc = p->h_proc;
    LeaveCriticalSection(&p->cs);
    if (!reaped) {
        DWORD wr = wait_or_close(h_proc, p->close_evt, timeout_ms < 0 ? INFINITE : (DWORD)timeout_ms);
        if (wr == WAIT_OBJECT_0 + 1) {
            set_err(err_buf, err_cap, BADARG, "process handle is closed");
            proc_release(p);
            return -1;
        }
        if (wr == WAIT_TIMEOUT) {
            proc_release(p);
            return 0;
        }
        DWORD code = 0;
        if (wr != WAIT_OBJECT_0 || !GetExitCodeProcess(h_proc, &code)) {
            set_win_err(err_buf, err_cap, wr != WAIT_OBJECT_0 ? "WaitForSingleObject failed" : "GetExitCodeProcess failed",
                        GetLastError());
            proc_release(p);
            return -1;
        }
        EnterCriticalSection(&p->cs);
        record_exit(p, code);
        LeaveCriticalSection(&p->cs);
    }
    EnterCriticalSection(&p->cs);
    if (out_kind) *out_kind = p->exit_kind;
    if (out_code) *out_code = p->exit_code;
    LeaveCriticalSection(&p->cs);
    proc_release(p);
    return 1;
}

/* ---- child_terminate's waits (see the POSIX file): Windows has no zombies;
 * these wait on the process handle without recording the child as reaped. */
int32_t pion_proc_reaped(int64_t h, int32_t *out_kind, int32_t *out_code) {
    PionProc *p = slot_acquire(h);
    if (!p) return -1;
    EnterCriticalSection(&p->cs);
    int done = p->reaped;
    if (done) {
        if (out_kind) *out_kind = p->exit_kind;
        if (out_code) *out_code = p->exit_code;
    }
    LeaveCriticalSection(&p->cs);
    proc_release(p);
    return done ? 1 : 0;
}

int32_t pion_proc_wait_exit_noreap(int64_t h, int32_t timeout_ms, char *err_buf, int32_t err_cap) {
    PionProc *p = slot_acquire(h);
    if (!p) { set_err(err_buf, err_cap, BADARG, "process handle is closed"); return -1; }
    EnterCriticalSection(&p->cs);
    int reaped = p->reaped;
    HANDLE h_proc = p->h_proc;
    LeaveCriticalSection(&p->cs);
    int32_t rc = 1;
    if (!reaped) {
        DWORD wr = wait_or_close(h_proc, p->close_evt, timeout_ms < 0 ? INFINITE : (DWORD)timeout_ms);
        if (wr == WAIT_OBJECT_0 + 1) {
            set_err(err_buf, err_cap, BADARG, "process handle is closed");
            proc_release(p);
            return -1;
        }
        if (wr == WAIT_TIMEOUT) {
            rc = 0;
        } else if (wr != WAIT_OBJECT_0) {
            set_win_err(err_buf, err_cap, "WaitForSingleObject failed", GetLastError());
            rc = -1;
        }
    }
    proc_release(p);
    return rc;
}

/* ---- child_wait_event (see the POSIX file): WaitForMultipleObjects on the
 * process handle and std/os's termination / signal_notify events
 * (pion_os_signal_handles in std/os/csrc/os_win.c; 0 = none), lowest index
 * first, so a child exit is reported before a signal. */
/* See the POSIX file. */
int32_t pion_proc_term_mark(int64_t h, int32_t set) {
    PionProc *p = slot_acquire(h);
    if (!p) return -1;
    EnterCriticalSection(&p->cs);
    int32_t was = p->term_reported;
    if (set) p->term_reported = 1;
    LeaveCriticalSection(&p->cs);
    proc_release(p);
    return was;
}

int32_t pion_proc_wait_event(int64_t h, int32_t timeout_ms, int64_t term_h, int64_t notify_h,
                             int32_t *out_kind, int32_t *out_code, char *err_buf, int32_t err_cap) {
    PionProc *p = slot_acquire(h);
    if (!p) { set_err(err_buf, err_cap, BADARG, "process handle is closed"); return -1; }
    EnterCriticalSection(&p->cs);
    HANDLE h_proc = p->h_proc;
    LeaveCriticalSection(&p->cs);
    HANDLE hs[4];
    int what[4];
    DWORD n = 0;
    hs[n] = h_proc; what[n++] = 1;
    if (term_h) { hs[n] = (HANDLE)(intptr_t)term_h; what[n++] = 2; }
    if (notify_h) { hs[n] = (HANDLE)(intptr_t)notify_h; what[n++] = 3; }
    hs[n] = p->close_evt; what[n++] = -1;
    DWORD wr = WaitForMultipleObjects(n, hs, FALSE, timeout_ms < 0 ? INFINITE : (DWORD)timeout_ms);
    proc_release(p);
    if (wr == WAIT_TIMEOUT) return 0;
    if (wr >= WAIT_OBJECT_0 + n) {
        set_win_err(err_buf, err_cap, "WaitForMultipleObjects failed", GetLastError());
        return -1;
    }
    int ev = what[wr - WAIT_OBJECT_0];
    if (ev == -1) set_err(err_buf, err_cap, BADARG, "process handle is closed");
    if (ev != 1) return ev;
    return pion_proc_wait_timeout(h, 0, out_kind, out_code, err_buf, err_cap);
}

/* ---- pid_exe: QueryFullProcessImageNameW ------------------------------- */
char *pion_proc_pid_exe(int32_t pid, char *err_buf, int32_t err_cap) {
    if (pid <= 0) {
        set_err(err_buf, err_cap, BADARG, "pid must be > 0");
        return NULL;
    }
    HANDLE h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION | SYNCHRONIZE, FALSE, (DWORD)pid);
    if (!h) h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, (DWORD)pid);
    if (!h) {
        DWORD e = GetLastError();
        char ctx[64];
        snprintf(ctx, sizeof(ctx), "pid_exe(%d): OpenProcess failed", (int)pid);
        /* ERROR_INVALID_PARAMETER: no process has this PID. */
        set_win_err_kind(err_buf, err_cap, e == ERROR_INVALID_PARAMETER ? PION_IOERR_NOT_FOUND : pion_ioerr_kind_from_win32(e),
                         ctx, e);
        return NULL;
    }
    /* Exited (its object still held open somewhere): WaitForSingleObject,
     * not GetExitCodeProcess, whose STILL_ACTIVE (259) is also a real exit code. */
    if (WaitForSingleObject(h, 0) == WAIT_OBJECT_0) {
        CloseHandle(h);
        set_errf(err_buf, err_cap, PION_IOERR_NOT_FOUND, 0, "pid_exe(%d): the process has exited", (int)pid);
        return NULL;
    }
    DWORD cap = 512;
    char *out = NULL;
    for (;;) {
        WCHAR *w = (WCHAR *)malloc((size_t)cap * sizeof(WCHAR));
        if (!w) {
            set_err(err_buf, err_cap, OOM, "out of memory");
            break;
        }
        DWORD n = cap;
        if (QueryFullProcessImageNameW(h, 0, w, &n)) {
            out = wide_to_utf8(w);
            free(w);
            if (!out) set_err(err_buf, err_cap, OOM, "out of memory");
            break;
        }
        DWORD e = GetLastError();
        free(w);
        if (e == ERROR_INSUFFICIENT_BUFFER && cap < 32768) {
            cap *= 4;
            continue;
        }
        char ctx[64];
        snprintf(ctx, sizeof(ctx), "pid_exe(%d): QueryFullProcessImageNameW failed", (int)pid);
        /* The System process (4) and other kernel processes have no image file. */
        set_win_err_kind(err_buf, err_cap, e == ERROR_GEN_FAILURE || e == ERROR_INVALID_PARAMETER ? PION_IOERR_NOT_FOUND
                                                                                                : pion_ioerr_kind_from_win32(e),
                         ctx, e);
        break;
    }
    CloseHandle(h);
    return out;
}

/* ---- pid_start_time: GetProcessTimes creation time (100 ns units after
 * 1601-01-01 UTC, fixed at creation). NotFound for a missing or exited
 * process. */
int32_t pion_proc_pid_start_time(int32_t pid, int64_t *out, char *err_buf, int32_t err_cap) {
    if (pid <= 0) {
        set_err(err_buf, err_cap, BADARG, "pid must be > 0");
        return -1;
    }
    HANDLE h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION | SYNCHRONIZE, FALSE, (DWORD)pid);
    if (!h) {
        DWORD e = GetLastError();
        char ctx[64];
        snprintf(ctx, sizeof(ctx), "pid_start_time(%d): OpenProcess failed", (int)pid);
        set_win_err_kind(err_buf, err_cap, e == ERROR_INVALID_PARAMETER ? PION_IOERR_NOT_FOUND : pion_ioerr_kind_from_win32(e),
                         ctx, e);
        return -1;
    }
    FILETIME created, exited, kernel, user;
    int32_t rc = -1;
    if (WaitForSingleObject(h, 0) == WAIT_OBJECT_0) { /* exited; see pid_exe */
        set_errf(err_buf, err_cap, PION_IOERR_NOT_FOUND, 0, "pid_start_time(%d): the process has exited", (int)pid);
    } else if (!GetProcessTimes(h, &created, &exited, &kernel, &user)) {
        set_win_err(err_buf, err_cap, "pid_start_time: GetProcessTimes failed", GetLastError());
    } else {
        *out = (int64_t)(((uint64_t)created.dwHighDateTime << 32) | (uint64_t)created.dwLowDateTime);
        rc = 0;
    }
    CloseHandle(h);
    return rc;
}

int32_t pion_proc_is_windows(void) {
    return 1;
}

#endif /* _WIN32 */
