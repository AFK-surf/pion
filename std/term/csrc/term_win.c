/* std/term Windows glue (MSVC, MinGW-w64 and arm64 Windows; kernel32 + CRT
 * only): console size, raw mode with VT input, raw key-byte reads (UTF-16
 * console input as UTF-8), no-echo password reads and VT output.
 * Linked only into programs that import `term` (`[link.windows] c_sources`). */
#ifdef _WIN32

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>

#include <io.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>

#include "pion_ioerr.h"

#ifndef ENABLE_VIRTUAL_TERMINAL_INPUT
#define ENABLE_VIRTUAL_TERMINAL_INPUT 0x0200
#endif
#ifndef ENABLE_VIRTUAL_TERMINAL_PROCESSING
#define ENABLE_VIRTUAL_TERMINAL_PROCESSING 0x0004
#endif

/* Errors fill a std/ioerr record (`pion_ioerr.h`): kind, raw code, message. */
static void set_err(char *buf, int32_t cap, int32_t kind, int64_t code, const char *msg) {
    pion_ioerr_set(buf, cap, kind, code, msg);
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

static HANDLE fd_handle(int32_t fd) {
    if (fd < 0 || fd > 2) return NULL;
    intptr_t raw = _get_osfhandle(fd);
    if (raw == -1 || raw == -2 || raw == 0) return NULL;
    return (HANDLE)raw;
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

static int is_console(HANDLE h) {
    DWORD mode = 0;
    return h && GetConsoleMode(h, &mode);
}

int32_t pion_term_is_windows(void) {
    return 1;
}

int32_t pion_term_isatty(int32_t fd) {
    HANDLE h = fd_handle(fd);
    if (!h) return 0;
    if (_isatty(fd) && is_console(h)) return 1;
    return is_msys_pty(h) ? 1 : 0;
}

int32_t pion_term_size(int32_t fd, int32_t *cols, int32_t *rows) {
    HANDLE h = fd_handle(fd);
    if (!h || !is_console(h)) return 0;
    CONSOLE_SCREEN_BUFFER_INFO info;
    HANDLE out = h;
    HANDLE opened = NULL;
    if (!GetConsoleScreenBufferInfo(out, &info)) {
        /* An input handle: ask the console's active screen buffer. */
        opened = CreateFileW(L"CONOUT$", GENERIC_READ | GENERIC_WRITE,
                             FILE_SHARE_READ | FILE_SHARE_WRITE, NULL, OPEN_EXISTING, 0, NULL);
        if (opened == INVALID_HANDLE_VALUE) return 0;
        out = opened;
        if (!GetConsoleScreenBufferInfo(out, &info)) {
            CloseHandle(opened);
            return 0;
        }
    }
    if (opened) CloseHandle(opened);
    int32_t c = (int32_t)(info.srWindow.Right - info.srWindow.Left + 1);
    int32_t r = (int32_t)(info.srWindow.Bottom - info.srWindow.Top + 1);
    if (c <= 0 || r <= 0) return 0;
    *cols = c;
    *rows = r;
    return 1;
}

/* ---- Raw mode -------------------------------------------------------------
 * Windows raw mode is a property of the console input buffer: `fd` must be a
 * console, and the mode change applies to the console input (stdin). */
static CRITICAL_SECTION g_cs;      /* raw-mode state, password reads */
static CRITICAL_SECTION g_read_cs; /* read_input's carry-over state */
static INIT_ONCE g_once = INIT_ONCE_STATIC_INIT;
/* The console input buffer has one mode whichever fd raw mode was asked
 * through: it is saved once, by the first make_raw, and `g_raw_fds` records
 * the fds that asked. restore through any of them puts it back once. */
static int g_raw_active = 0;
static unsigned g_raw_fds = 0;
static DWORD g_saved_mode = 0;
static HANDLE g_saved_handle = NULL;

static HANDLE g_pw_restored = NULL; /* manual reset: read_password put the mode back */
static HANDLE g_pw_test_woke = NULL; /* auto reset: test hook, the handler woke the read */

static BOOL CALLBACK init_cs(PINIT_ONCE once, PVOID param, PVOID *ctx) {
    (void)once; (void)param; (void)ctx;
    InitializeCriticalSection(&g_cs);
    InitializeCriticalSection(&g_read_cs);
    g_pw_restored = CreateEventW(NULL, TRUE, TRUE, NULL);
    g_pw_test_woke = CreateEventW(NULL, FALSE, FALSE, NULL);
    return TRUE;
}

static void ensure_init(void) {
    InitOnceExecuteOnce(&g_once, init_cs, NULL, NULL);
}

static HANDLE console_input(char *err_buf, int32_t err_cap, const char *ctx) {
    HANDLE in = GetStdHandle(STD_INPUT_HANDLE);
    if (!in || in == INVALID_HANDLE_VALUE || !is_console(in)) {
        char msg[128];
        snprintf(msg, sizeof(msg), "%s: stdin is not a console", ctx);
        set_err(err_buf, err_cap, PION_IOERR_UNSUPPORTED, 0, msg);
        return NULL;
    }
    return in;
}

static void restore_all_at_exit(void) {
    ensure_init();
    EnterCriticalSection(&g_cs);
    if (g_raw_active) {
        (void)SetConsoleMode(g_saved_handle, g_saved_mode);
        g_raw_active = 0;
        g_raw_fds = 0;
    }
    LeaveCriticalSection(&g_cs);
}

int32_t pion_term_make_raw(int32_t fd, char *err_buf, int32_t err_cap) {
    ensure_init();
    if (fd < 0 || fd > 2) {
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, 0, "make_raw: fd must be 0, 1 or 2");
        return -1;
    }
    if (!is_console(fd_handle(fd))) {
        set_err(err_buf, err_cap, PION_IOERR_UNSUPPORTED, 0, "make_raw: not a console");
        return -1;
    }
    HANDLE in = console_input(err_buf, err_cap, "make_raw");
    if (!in) return -1;
    EnterCriticalSection(&g_cs);
    if (g_raw_active) {
        g_raw_fds |= 1u << fd; /* the one console input is already raw */
        LeaveCriticalSection(&g_cs);
        return 0;
    }
    DWORD mode = 0;
    if (!GetConsoleMode(in, &mode)) {
        DWORD e = GetLastError();
        LeaveCriticalSection(&g_cs);
        set_win_err(err_buf, err_cap, "make_raw: GetConsoleMode failed", e);
        return -1;
    }
    DWORD raw = mode & ~(DWORD)(ENABLE_ECHO_INPUT | ENABLE_PROCESSED_INPUT | ENABLE_LINE_INPUT);
    raw |= ENABLE_VIRTUAL_TERMINAL_INPUT;
    if (!SetConsoleMode(in, raw)) {
        DWORD e = GetLastError();
        LeaveCriticalSection(&g_cs);
        set_win_err(err_buf, err_cap, "make_raw: SetConsoleMode failed", e);
        return -1;
    }
    static int atexit_done = 0;
    g_saved_mode = mode;
    g_saved_handle = in;
    g_raw_active = 1;
    g_raw_fds = 1u << fd;
    if (!atexit_done) {
        atexit_done = 1;
        (void)atexit(restore_all_at_exit);
    }
    LeaveCriticalSection(&g_cs);
    return 0;
}

int32_t pion_term_restore(int32_t fd, char *err_buf, int32_t err_cap) {
    ensure_init();
    if (fd < 0 || fd > 2) {
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, 0, "restore: fd must be 0, 1 or 2");
        return -1;
    }
    EnterCriticalSection(&g_cs);
    int32_t rc = 0;
    if (g_raw_active && (g_raw_fds & (1u << fd))) {
        if (!SetConsoleMode(g_saved_handle, g_saved_mode)) {
            set_win_err(err_buf, err_cap, "restore: SetConsoleMode failed", GetLastError());
            rc = -1;
        } else {
            g_raw_active = 0;
            g_raw_fds = 0;
        }
    }
    LeaveCriticalSection(&g_cs);
    return rc;
}

/* ---- Raw reads --------------------------------------------------------------
 * Console: wait on the input handle, drop records that carry no character
 * (key-up, focus, mouse, window-size events; Ctrl+Space / Ctrl+@ do carry
 * NUL) and ReadConsoleW the rest, as UTF-8. UTF-8 bytes beyond max_bytes
 * are kept for the next call (the buffer holds a whole read), and a high
 * surrogate ending a read waits for its low half. All under g_read_cs.
 * Pipes poll PeekNamedPipe; files and other handles ReadFile directly. */
#define PION_TERM_WREAD 32
static uint8_t g_pending[PION_TERM_WREAD * 3 + 8];
static int g_pending_len = 0;
static WCHAR g_high_surrogate = 0;
static int g_cooked_line_more = 0;

static int64_t mono_ms(void) {
    return (int64_t)GetTickCount64();
}

static int32_t take_pending(uint8_t *buf, int32_t max_bytes) {
    int32_t n = g_pending_len < max_bytes ? g_pending_len : max_bytes;
    memcpy(buf, g_pending, (size_t)n);
    memmove(g_pending, g_pending + n, (size_t)(g_pending_len - n));
    g_pending_len -= n;
    return n;
}

static int is_char_record(const INPUT_RECORD *r) {
    if (r->EventType != KEY_EVENT || !r->Event.KeyEvent.bKeyDown) return 0;
    if (r->Event.KeyEvent.uChar.UnicodeChar != 0) return 1;
    /* Ctrl+Space / Ctrl+@ produce NUL, a real key for a terminal UI. */
    DWORD ctrl = LEFT_CTRL_PRESSED | RIGHT_CTRL_PRESSED;
    WORD vk = r->Event.KeyEvent.wVirtualKeyCode;
    return (r->Event.KeyEvent.dwControlKeyState & ctrl) && (vk == VK_SPACE || vk == '2');
}

static int is_line_terminator(const INPUT_RECORD *r) {
    if (r->EventType != KEY_EVENT || !r->Event.KeyEvent.bKeyDown) return 0;
    return r->Event.KeyEvent.uChar.UnicodeChar == L'\r';
}

static int console_input_ready(HANDLE in, int cooked, int *has_pending,
                               char *err_buf, int32_t err_cap, int *error) {
    INPUT_RECORD recs[64];
    DWORD n = 0;
    *error = 0;
    *has_pending = 0;
    if (!PeekConsoleInputW(in, recs, 64, &n)) {
        set_win_err(err_buf, err_cap, "PeekConsoleInputW failed", GetLastError());
        *error = 1;
        return 0;
    }
    if (cooked) {
        for (DWORD i = 0; i < n; i++) {
            if (is_line_terminator(&recs[i])) return 1;
        }
        DWORD total = 0;
        if (n == 64 && GetNumberOfConsoleInputEvents(in, &total) && total > 64) {
            INPUT_RECORD *all = (INPUT_RECORD *)malloc((size_t)total * sizeof(INPUT_RECORD));
            if (all) {
                DWORD got = 0;
                if (PeekConsoleInputW(in, all, total, &got)) {
                    int ready = 0;
                    for (DWORD i = 0; i < got; i++) {
                        if (is_line_terminator(&all[i])) {
                            ready = 1;
                            break;
                        }
                    }
                    free(all);
                    if (ready) return 1;
                    *has_pending = (got > 0);
                    return 0;
                }
                free(all);
            }
            *has_pending = 1;
            return 0;
        }
        if (n > 0) *has_pending = 1;
        return 0;
    }
    for (DWORD i = 0; i < n; i++) {
        if (is_char_record(&recs[i])) return 1;
    }
    /* Only non-character records: consume them so the handle resets. */
    if (n > 0) {
        DWORD got = 0;
        (void)ReadConsoleInputW(in, recs, n, &got);
    }
    return 0;
}

static int32_t read_console(HANDLE in, uint8_t *buf, int32_t max_bytes, int32_t timeout_ms,
                            char *err_buf, int32_t err_cap) {
    int64_t deadline = timeout_ms > 0 ? mono_ms() + timeout_ms : 0;
    DWORD nap = 1;
    for (;;) {
        DWORD cmode = 0;
        int line_mode = (GetConsoleMode(in, &cmode) && (cmode & ENABLE_LINE_INPUT) != 0);
        if (!line_mode) g_cooked_line_more = 0;
        int cooked = (timeout_ms >= 0 && line_mode);
        if (!(line_mode && g_cooked_line_more)) {
            DWORD wait_ms = INFINITE;
            if (timeout_ms == 0) {
                wait_ms = 0;
            } else if (timeout_ms > 0) {
                int64_t left = deadline - mono_ms();
                if (left <= 0) return -1;
                wait_ms = (DWORD)left;
            }
            DWORD w = WaitForSingleObject(in, wait_ms);
            if (w == WAIT_TIMEOUT) return -1;
            if (w != WAIT_OBJECT_0) {
                set_win_err(err_buf, err_cap, "WaitForSingleObject(console) failed", GetLastError());
                return -2;
            }
            int error = 0;
            int has_pending = 0;
            if (!console_input_ready(in, cooked, &has_pending, err_buf, err_cap, &error)) {
                if (error) return -2;
                if (timeout_ms == 0) return -1;
                if (has_pending) {
                    int64_t left = deadline - mono_ms();
                    if (left <= 0) return -1;
                    DWORD sl = nap < (DWORD)left ? nap : (DWORD)left;
                    Sleep(sl);
                    if (nap < 16) nap *= 2;
                }
                continue;
            }
        }
        WCHAR wbuf[PION_TERM_WREAD + 1];
        DWORD start = 0;
        if (g_high_surrogate) {
            wbuf[0] = g_high_surrogate;
            g_high_surrogate = 0;
            start = 1;
        }
        DWORD raw_got = 0;
        if (!ReadConsoleW(in, wbuf + start, PION_TERM_WREAD, &raw_got, NULL)) {
            g_cooked_line_more = 0;
            set_win_err(err_buf, err_cap, "ReadConsoleW failed", GetLastError());
            return -2;
        }
        if (line_mode) {
            WCHAR eol = (cmode & ENABLE_PROCESSED_INPUT) ? L'\n' : L'\r';
            g_cooked_line_more = (raw_got == PION_TERM_WREAD && wbuf[start + raw_got - 1] != eol);
        }
        DWORD got = raw_got + start;
        if (got > 0 && wbuf[got - 1] >= 0xD800 && wbuf[got - 1] <= 0xDBFF) {
            g_high_surrogate = wbuf[--got]; /* its low half comes next */
        }
        if (got == 0) continue;
        char utf8[(PION_TERM_WREAD + 1) * 3 + 4];
        int n = WideCharToMultiByte(CP_UTF8, 0, wbuf, (int)got, utf8, (int)sizeof(utf8), NULL, NULL);
        if (n <= 0) continue;
        int32_t take = n < max_bytes ? n : max_bytes;
        memcpy(buf, utf8, (size_t)take);
        int rest = n - take;
        if (rest > 0) {
            memcpy(g_pending, utf8 + take, (size_t)rest); /* rest < sizeof(g_pending) */
            g_pending_len = rest;
        }
        return take;
    }
}

int32_t pion_term_read(uint8_t *buf, int32_t max_bytes, int32_t timeout_ms,
                       char *err_buf, int32_t err_cap) {
    ensure_init();
    if (!buf || max_bytes <= 0) {
        set_err(err_buf, err_cap, PION_IOERR_INVALID_INPUT, 0, "max_bytes must be > 0");
        return -2;
    }
    EnterCriticalSection(&g_read_cs);
    int32_t r = 0;
    if (g_pending_len > 0) {
        r = take_pending(buf, max_bytes);
        LeaveCriticalSection(&g_read_cs);
        return r;
    }
    HANDLE in = GetStdHandle(STD_INPUT_HANDLE);
    if (!in || in == INVALID_HANDLE_VALUE) {
        LeaveCriticalSection(&g_read_cs);
        set_err(err_buf, err_cap, PION_IOERR_OTHER, ERROR_INVALID_HANDLE, "stdin is closed");
        return -2;
    }
    if (is_console(in)) {
        r = read_console(in, buf, max_bytes, timeout_ms, err_buf, err_cap);
        LeaveCriticalSection(&g_read_cs);
        return r;
    }
    LeaveCriticalSection(&g_read_cs);
    if (GetFileType(in) == FILE_TYPE_PIPE) {
        int64_t deadline = timeout_ms > 0 ? mono_ms() + timeout_ms : 0;
        DWORD nap = 1;
        for (;;) {
            DWORD avail = 0;
            if (!PeekNamedPipe(in, NULL, 0, NULL, &avail, NULL)) {
                DWORD e = GetLastError();
                if (e == ERROR_BROKEN_PIPE) return 0;
                set_win_err(err_buf, err_cap, "PeekNamedPipe(stdin) failed", e);
                return -2;
            }
            if (avail > 0) break;
            if (timeout_ms == 0) return -1;
            if (timeout_ms > 0) {
                int64_t left = deadline - mono_ms();
                if (left <= 0) return -1;
                if ((int64_t)nap > left) nap = (DWORD)left;
            }
            Sleep(nap);
            if (nap < 16) nap *= 2;
        }
    }
    DWORD got = 0;
    if (!ReadFile(in, buf, (DWORD)max_bytes, &got, NULL)) {
        DWORD e = GetLastError();
        if (e == ERROR_BROKEN_PIPE || e == ERROR_HANDLE_EOF) return 0;
        set_win_err(err_buf, err_cap, "ReadFile(stdin) failed", e);
        return -2;
    }
    return (int32_t)got;
}

/* ---- Password ---------------------------------------------------------------
 * Echo, line input and Ctrl+C processing all off: the read takes key
 * characters one at a time and edits the line itself (Backspace only), like
 * Python getpass's msvcrt.getwch loop.
 * Ctrl+C is then an ordinary character in the input buffer, read in order
 * with the rest, so it ends the read whatever the timing. (With processing
 * on, the console turns 0x03 into a control event that aborts only a
 * ReadConsoleW already pending, and skips the event's handlers altogether in
 * a process started with Ctrl+C ignored: a 0x03 that arrived just before the
 * read was pending was lost and the read waited forever for a line.) Having
 * read 0x03 the call restores the mode, drops pending input and returns
 * Err "interrupted by signal 2"; it raises no console control event (as
 * getpass raises KeyboardInterrupt in its own process only): what to do
 * with the interrupt is the caller's choice.
 *
 * Other control events (close, logoff, shutdown, a Ctrl+Break or Ctrl+C
 * another process generates) arrive on a system thread through on_pw_ctrl,
 * which records the first one and passes it on (FALSE) once the mode is
 * back. It may run after the reader checked for an event and before its
 * ReadConsoleW is pending, so "check for an event, then read" is one step
 * under g_pw_lock (g_pw_state ARMED -> READING), and a handler that finds
 * the reader READING drops pending input and writes one Enter key record
 * that ends the read whenever it starts. (If the input handle cannot be
 * written, CancelSynchronousIo on the reading thread is the fallback; it
 * only cancels a read already in the kernel, so in that case an event in the
 * few instructions before ReadConsoleW is caught only by the next key.) The
 * reader sees the event, returns to IDLE, flushes the input (which also
 * drops that Enter), restores the mode and signals g_pw_restored. The
 * handler waits for that signal (at most 2 s, then it restores the mode
 * itself) before passing the event on, so a default handler ends the
 * process with echo on; restoring it from the handler first would turn a
 * read that has not started yet into a line read, which would keep the LF
 * of the injected Enter for the next reader.
 *
 * Lock rule. Windows runs the handlers one after another holding its own
 * handler-list lock, which SetConsoleCtrlHandler also takes, and the std/os
 * handler never returns from close / logoff / shutdown (the process keeps
 * running its cleanup until it exits). So: (1) a handler here never takes
 * g_cs or g_read_cs and waits for the reader only while g_pw_state is not
 * IDLE, and the reader does nothing in that state that needs the
 * handler-list lock; (2) SetConsoleCtrlHandler is called only while
 * g_pw_state is IDLE and g_pw_lock is not held; (3) after a close / logoff /
 * shutdown event the handler is left registered (a no-op while IDLE): the
 * handler-list lock may be held for good by then. */
enum { PW_IDLE = 0, PW_ARMED = 1, PW_READING = 2 };
static SRWLOCK g_pw_lock = SRWLOCK_INIT;
static int g_pw_state = PW_IDLE;
static HANDLE g_pw_in = NULL;
static HANDLE g_pw_thread = NULL;
static DWORD g_pw_mode = 0;
static volatile LONG g_pw_event = -1;
static int g_pw_handler_on = 0; /* on_pw_ctrl registered; under g_cs */
/* Test hook: the control event to run the handler with once, on its own
 * thread, in the window between the reader's event check and ReadConsoleW
 * (-1: none). */
static volatile LONG g_pw_test_event = -1;

/* Shared with runtime/pion_rt.c and std/proc so handler registration cannot
 * slip above std/proc's temporary CTRL_C_EVENT guard while IgnoreCtrlC is
 * cleared for ConPTY child creation. on_pw_ctrl never acquires it. */
extern void pion_win_spawn_lock(void);
extern void pion_win_spawn_unlock(void);

static int pw_wake_reader(HANDLE in) {
    INPUT_RECORD rec;
    memset(&rec, 0, sizeof(rec));
    rec.EventType = KEY_EVENT;
    rec.Event.KeyEvent.bKeyDown = TRUE;
    rec.Event.KeyEvent.wRepeatCount = 1;
    rec.Event.KeyEvent.wVirtualKeyCode = VK_RETURN;
    rec.Event.KeyEvent.wVirtualScanCode = 0x1C; /* Enter's set-1 scan code (no user32) */
    rec.Event.KeyEvent.uChar.UnicodeChar = L'\r';
    DWORD wrote = 0;
    return WriteConsoleInputW(in, &rec, 1, &wrote) && wrote == 1;
}

static BOOL WINAPI on_pw_ctrl(DWORD type) {
    HANDLE in = NULL;
    DWORD mode = 0;
    AcquireSRWLockExclusive(&g_pw_lock);
    if (g_pw_state != PW_IDLE) {
        in = g_pw_in;
        mode = g_pw_mode;
        InterlockedCompareExchange(&g_pw_event, (LONG)type, -1);
        if (g_pw_state == PW_READING) {
            (void)FlushConsoleInputBuffer(in);
            if (!pw_wake_reader(in) && g_pw_thread) (void)CancelSynchronousIo(g_pw_thread);
        }
    }
    ReleaseSRWLockExclusive(&g_pw_lock);
    if (in) {
        if (g_pw_test_woke) (void)SetEvent(g_pw_test_woke);
        if (!g_pw_restored || WaitForSingleObject(g_pw_restored, 2000) != WAIT_OBJECT_0) {
            (void)SetConsoleMode(in, mode);
        }
    }
    return FALSE;
}

static DWORD WINAPI pw_test_ctrl_thread(LPVOID arg) {
    (void)on_pw_ctrl((DWORD)(uintptr_t)arg);
    return 0;
}

/* sig 2: the handler runs with CTRL_BREAK_EVENT; 15: with CTRL_CLOSE_EVENT. */
int32_t pion_term_test_ctrl_in_password_read(int32_t sig) {
    LONG type = sig == 2 ? (LONG)CTRL_BREAK_EVENT : sig == 15 ? (LONG)CTRL_CLOSE_EVENT : -1;
    if (type < 0) return -1;
    InterlockedExchange(&g_pw_test_event, type);
    return 0;
}

static LONG pw_event(void) {
    return InterlockedCompareExchange(&g_pw_event, -1, -1);
}

/* close / logoff / shutdown: the process is ending (rule (3) above). */
static int pw_event_ends_process(LONG ev) {
    return ev == CTRL_CLOSE_EVENT || ev == CTRL_LOGOFF_EVENT || ev == CTRL_SHUTDOWN_EVENT;
}

static void free_secret(WCHAR *w, size_t cap) {
    if (w) SecureZeroMemory(w, cap * sizeof(WCHAR));
    free(w);
}

/* After an Enter read as CR: a LF right behind it (pasted CR LF) belongs to
 * the same line ending; consume it with the records before it (key-ups and
 * other events without a character). */
static void drop_pending_lf(HANDLE in) {
    INPUT_RECORD recs[64];
    DWORD n = 0;
    if (!PeekConsoleInputW(in, recs, 64, &n)) return;
    for (DWORD i = 0; i < n; i++) {
        if (!is_char_record(&recs[i])) continue;
        if (recs[i].Event.KeyEvent.uChar.UnicodeChar == L'\n') {
            DWORD got = 0;
            (void)ReadConsoleInputW(in, recs, i + 1, &got);
        }
        return;
    }
}

/* Writes UTF-8 `s` to stderr: WriteConsoleW on a console, bytes otherwise. */
static void write_stderr_utf8(const char *s) {
    HANDLE h = GetStdHandle(STD_ERROR_HANDLE);
    if (!h || h == INVALID_HANDLE_VALUE || !s || s[0] == '\0') return;
    if (is_console(h)) {
        int n = MultiByteToWideChar(CP_UTF8, 0, s, -1, NULL, 0);
        WCHAR *w = n > 0 ? (WCHAR *)malloc((size_t)n * sizeof(WCHAR)) : NULL;
        if (w && MultiByteToWideChar(CP_UTF8, 0, s, -1, w, n) == n) {
            DWORD done = 0;
            (void)WriteConsoleW(h, w, (DWORD)(n - 1), &done, NULL);
        }
        free(w);
        return;
    }
    DWORD done = 0;
    (void)WriteFile(h, s, (DWORD)strlen(s), &done, NULL);
}

char *pion_term_read_password(const char *prompt, char *err_buf, int32_t err_cap) {
    ensure_init();
    HANDLE in = console_input(err_buf, err_cap, "read_password");
    if (!in) return NULL;
    EnterCriticalSection(&g_read_cs);
    g_cooked_line_more = 0;
    LeaveCriticalSection(&g_read_cs);
    EnterCriticalSection(&g_cs);
    DWORD mode = 0;
    if (!GetConsoleMode(in, &mode)) {
        DWORD e = GetLastError();
        LeaveCriticalSection(&g_cs);
        set_win_err(err_buf, err_cap, "read_password: GetConsoleMode failed", e);
        return NULL;
    }
    HANDLE thread = NULL;
    if (!DuplicateHandle(GetCurrentProcess(), GetCurrentThread(), GetCurrentProcess(), &thread,
                         THREAD_TERMINATE, FALSE, 0)) {
        thread = NULL;
    }
    /* Registered while IDLE (rule (2)); may still be on from a read that
     * ended with close / logoff / shutdown. */
    if (!g_pw_handler_on) {
        pion_win_spawn_lock();
        if (SetConsoleCtrlHandler(on_pw_ctrl, TRUE)) g_pw_handler_on = 1;
        pion_win_spawn_unlock();
    }
    AcquireSRWLockExclusive(&g_pw_lock);
    g_pw_in = in;
    g_pw_mode = mode;
    g_pw_thread = thread;
    InterlockedExchange(&g_pw_event, -1);
    if (g_pw_restored) (void)ResetEvent(g_pw_restored);
    g_pw_state = PW_ARMED;
    ReleaseSRWLockExclusive(&g_pw_lock);
    DWORD quiet = mode & ~(DWORD)(ENABLE_ECHO_INPUT | ENABLE_LINE_INPUT | ENABLE_PROCESSED_INPUT |
                                  ENABLE_VIRTUAL_TERMINAL_INPUT);
    const char *what = NULL;
    int32_t what_kind = PION_IOERR_OTHER; /* the kind of `what` when `err` is 0 */
    DWORD err = 0;
    size_t cap = 128, len = 0;
    WCHAR *w = (WCHAR *)malloc(cap * sizeof(WCHAR));
    int done = 0, ctrl_c = 0, aborted = 0;
    if (!w) {
        what = "read_password: out of memory";
        what_kind = PION_IOERR_OUT_OF_MEMORY;
    } else if (!SetConsoleMode(in, quiet)) {
        err = GetLastError();
        what = "read_password: SetConsoleMode failed";
    } else if (pw_event() == -1) {
        write_stderr_utf8(prompt); /* only now that echo is off */
    }
    while (!what && !done && !ctrl_c && !aborted) {
        /* No event yet -> READING, atomically with respect to on_pw_ctrl:
         * from here on an event wakes the read below. */
        AcquireSRWLockExclusive(&g_pw_lock);
        int interrupted = pw_event() != -1;
        if (!interrupted) g_pw_state = PW_READING;
        ReleaseSRWLockExclusive(&g_pw_lock);
        if (interrupted) break;
        LONG test_ev = InterlockedExchange(&g_pw_test_event, -1);
        if (test_ev != -1 && g_pw_test_woke) {
            (void)ResetEvent(g_pw_test_woke);
            HANDLE t = CreateThread(NULL, 0, pw_test_ctrl_thread, (LPVOID)(uintptr_t)test_ev, 0, NULL);
            if (t) {
                (void)WaitForSingleObject(g_pw_test_woke, 10000);
                CloseHandle(t);
            }
        }
        /* One character per read: what follows the Enter stays in the
         * input buffer for the next reader, as after a line read. */
        WCHAR c = 0;
        DWORD got = 0;
        SetLastError(0);
        BOOL ok = ReadConsoleW(in, &c, 1, &got, NULL);
        DWORD read_err = GetLastError();
        AcquireSRWLockExclusive(&g_pw_lock);
        g_pw_state = PW_ARMED;
        interrupted = pw_event() != -1;
        ReleaseSRWLockExclusive(&g_pw_lock);
        if (interrupted) break;
        if (!ok || got == 0) {
            /* Never retried: an aborted read (ERROR_OPERATION_ABORTED, e.g.
             * an interrupt generated while the read was pending) is an
             * interrupt, anything else a read failure. */
            if (read_err == ERROR_OPERATION_ABORTED) {
                aborted = 1;
            } else {
                err = ok ? 0 : read_err;
                what = ok ? "read_password: console read returned no input"
                          : "read_password: ReadConsoleW failed";
            }
            break;
        }
        if (c == L'\r' || c == L'\n') {
            done = 1;
            if (c == L'\r') drop_pending_lf(in);
        } else if (c == 0x03) {
            ctrl_c = 1;
        } else if (c == 0x08 || c == 0x7F) {
            /* Backspace: drop the last character (both halves of a
             * surrogate pair). */
            if (len > 0) len--;
            if (len > 0 && w[len] >= 0xDC00 && w[len] <= 0xDFFF && w[len - 1] >= 0xD800 &&
                w[len - 1] <= 0xDBFF) {
                len--;
            }
        } else if (len + 1 >= 32768) {
            what = "read_password: line longer than 32 Ki characters";
            what_kind = PION_IOERR_INVALID_DATA;
        } else {
            if (len + 2 > cap) {
                /* Grow by copying, so the old block is wiped, not left
                 * behind by realloc. */
                WCHAR *nw = (WCHAR *)malloc(cap * 2 * sizeof(WCHAR));
                if (!nw) {
                    what = "read_password: out of memory";
                    what_kind = PION_IOERR_OUT_OF_MEMORY;
                    break;
                }
                memcpy(nw, w, len * sizeof(WCHAR));
                free_secret(w, cap);
                w = nw;
                cap *= 2;
            }
            w[len++] = c;
        }
    }
    /* Back to IDLE first: on_pw_ctrl no longer touches the console, so the
     * flush below is the last word on its input. */
    AcquireSRWLockExclusive(&g_pw_lock);
    g_pw_state = PW_IDLE;
    g_pw_in = NULL;
    g_pw_thread = NULL;
    LONG ev = pw_event();
    ReleaseSRWLockExclusive(&g_pw_lock);
    /* Interrupted or failed mid-line (too long, out of memory, read error):
     * drop pending input so no part of a password (nor an Enter that woke
     * the read) reaches the next reader of the console. A completed line
     * keeps what was typed after it, as a line read would. */
    if (ev != -1 || ctrl_c || aborted || (what && !done)) (void)FlushConsoleInputBuffer(in);
    (void)SetConsoleMode(in, mode);
    if (g_pw_restored) (void)SetEvent(g_pw_restored);
    if (g_pw_handler_on && !pw_event_ends_process(ev) && SetConsoleCtrlHandler(on_pw_ctrl, FALSE)) {
        g_pw_handler_on = 0;
    }
    if (thread) CloseHandle(thread);
    LeaveCriticalSection(&g_cs);

    if (ev != -1) {
        free_secret(w, cap);
        int sig = (ev == CTRL_C_EVENT || ev == CTRL_BREAK_EVENT) ? 2 : 15;
        char *m = pion_ioerr_tag(err_buf, err_cap, PION_IOERR_INTERRUPTED, ERROR_OPERATION_ABORTED);
        if (m) {
            snprintf(m, (size_t)(err_cap - PION_IOERR_HDR), "read_password: interrupted by signal %d (console event %ld)",
                     sig, (long)ev);
        }
        return NULL;
    }
    if (ctrl_c || aborted) {
        free_secret(w, cap);
        set_err(err_buf, err_cap, PION_IOERR_INTERRUPTED, ERROR_OPERATION_ABORTED,
                ctrl_c ? "read_password: interrupted by signal 2 (Ctrl+C)"
                                         : "read_password: interrupted by signal 2 (read aborted)");
        return NULL;
    }
    if (what) {
        free_secret(w, cap);
        if (err) set_win_err(err_buf, err_cap, what, err);
        else set_err(err_buf, err_cap, what_kind, 0, what);
        return NULL;
    }
    /* Ctrl+Z alone on the line is the console's EOF. */
    if (len == 1 && w[0] == 0x1A) {
        free_secret(w, cap);
        set_err(err_buf, err_cap, PION_IOERR_UNEXPECTED_EOF, 0, "read_password: EOF");
        return NULL;
    }
    /* An empty line is the only way to an empty password: a failed
     * conversion is an Err, never Ok(""). */
    int n = 0;
    if (len > 0) {
        n = WideCharToMultiByte(CP_UTF8, 0, w, (int)len, NULL, 0, NULL, NULL);
        if (n <= 0) {
            DWORD e = GetLastError();
            free_secret(w, cap);
            set_win_err(err_buf, err_cap, "read_password: UTF-16 to UTF-8 conversion failed", e);
            return NULL;
        }
    }
    char *out = (char *)malloc((size_t)n + 1);
    if (!out) {
        free_secret(w, cap);
        set_err(err_buf, err_cap, PION_IOERR_OUT_OF_MEMORY, 0, "read_password: out of memory");
        return NULL;
    }
    if (n > 0 && WideCharToMultiByte(CP_UTF8, 0, w, (int)len, out, n, NULL, NULL) != n) {
        DWORD e = GetLastError();
        SecureZeroMemory(out, (size_t)n + 1);
        free(out);
        free_secret(w, cap);
        set_win_err(err_buf, err_cap, "read_password: UTF-16 to UTF-8 conversion failed", e);
        return NULL;
    }
    out[n] = '\0';
    free_secret(w, cap);
    return out;
}

int32_t pion_term_enable_vt(int32_t fd) {
    /* Output streams only: on an input handle the same bit (0x0004) is
     * ENABLE_ECHO_INPUT and would turn echo back on. */
    if (fd != 1 && fd != 2) return 0;
    HANDLE h = fd_handle(fd);
    if (!h) return 0;
    DWORD mode = 0;
    if (GetConsoleMode(h, &mode)) {
        if (mode & ENABLE_VIRTUAL_TERMINAL_PROCESSING) return 1;
        return SetConsoleMode(h, mode | ENABLE_VIRTUAL_TERMINAL_PROCESSING) ? 1 : 0;
    }
    return is_msys_pty(h) ? 1 : 0;
}

#endif /* _WIN32 */
