/* std/dial Windows glue (MSVC, MinGW-w64 and arm64 Windows; kernel32 +
 * ws2_32 + CRT only): TCP connect with a deadline over every address
 * `GetAddrInfoW` returns (IPv4 and IPv6), Happy Eyeballs style (RFC 8305):
 * IPv6 and IPv4 interleaved, the next attempt started 250 ms after the
 * previous or as soon as one fails, the first to connect wins; single-threaded
 * over `select` (which reports a refused connect in `exceptfds` on every
 * Windows version). Windows retries a refused connect for about 2 s, except to
 * a loopback address, where it is told not to (`dial_win_ask_loopback_once`),
 * so a refused `::1` does not hold up `127.0.0.1`. Linked only into programs
 * that import `dial` (`[link.windows] c_sources`). */
#ifdef _WIN32

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>

#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>

#include "pion_ioerr.h"
#include "pion_win_sddl.h"
#include "dial_internal.h"
#include "dial_numeric.h"

static int64_t now_us(void);

int32_t pion_dial_is_windows(void) {
    return 1;
}

/* Fills the std/ioerr error record `rec` (`pion_ioerr.h`): kind, raw code
 * and the formatted message. */
static void set_errk(char *rec, int32_t cap, int32_t kind, int64_t code, const char *fmt, ...) {
    char *buf = pion_ioerr_tag(rec, cap, kind, code);
    if (!buf) return;
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, (size_t)(cap - PION_IOERR_HDR), fmt, ap);
    va_end(ap);
}

int32_t pion_dial_unix_connect(const char *path, int32_t path_len, int32_t timeout_ms,
                               char *err_buf, int32_t err_cap) {
    (void)path;
    (void)path_len;
    (void)timeout_ms;
    set_errk(err_buf, err_cap, PION_IOERR_UNSUPPORTED, 0, "connect: std/dial does not support AF_UNIX on Windows");
    return -1;
}

int32_t pion_dial_unix_listen(const char *path, int32_t path_len, int32_t backlog,
                              char *err_buf, int32_t err_cap) {
    (void)path;
    (void)path_len;
    (void)backlog;
    set_errk(err_buf, err_cap, PION_IOERR_UNSUPPORTED, 0, "listen: std/dial does not support AF_UNIX on Windows");
    return -1;
}

int32_t pion_dial_unix_accept(int32_t listen_fd, int32_t timeout_ms,
                              char *err_buf, int32_t err_cap) {
    (void)timeout_ms;
    if (listen_fd < 0) {
        set_errk(err_buf, err_cap, PION_IOERR_INVALID_INPUT, 0, "accept: invalid listen_fd");
        return -1;
    }
    set_errk(err_buf, err_cap, PION_IOERR_UNSUPPORTED, 0, "accept: std/dial does not support AF_UNIX on Windows");
    return -1;
}

int32_t pion_dial_unix_socketpair(int32_t *out_fds, char *err_buf, int32_t err_cap) {
    (void)out_fds;
    set_errk(err_buf, err_cap, PION_IOERR_UNSUPPORTED, 0, "socketpair: std/dial does not support AF_UNIX on Windows");
    return -1;
}

#ifndef PIPE_REJECT_REMOTE_CLIENTS
#define PIPE_REJECT_REMOTE_CLIENTS 0x00000008
#endif

static void win_err_text(DWORD err, char *out, size_t cap);
static WCHAR *utf8_to_wide(const char *s);

/* ---- Cross-platform Local IPC (Windows Named Pipe) ----------------------- */

typedef struct {
    WCHAR *pipe_name; /* NUL-terminated L"\\\\.\\pipe\\<name>" */
    HANDLE pending;   /* listening pipe instance, or INVALID_HANDLE_VALUE */
} PionLocalListener;

static int is_pipe_prefix(const char *s, size_t len) {
    if (len < 9) return 0;
    if (s[0] != '\\' || s[1] != '\\' || s[2] != '.' || s[3] != '\\' || s[8] != '\\') return 0;
    return (s[4] == 'p' || s[4] == 'P') && (s[5] == 'i' || s[5] == 'I') &&
           (s[6] == 'p' || s[6] == 'P') && (s[7] == 'e' || s[7] == 'E');
}

/* Normalizes `endpoint` (`\\.\pipe\<name>` or shorthand `<name>`) to a
 * malloc'd UTF-16 `L"\\\\.\\pipe\\<name>"` string (max 256 UTF-16 code units).
 * Rejects empty names, NUL bytes, leading `\`/`/` outside `\\.\pipe\`,
 * embedded `\`/`/` in `<name>`, invalid UTF-8, or overlong names. */
static WCHAR *normalize_pipe_name(const char *endpoint, int32_t endpoint_len,
                                  const char *op, char *err_buf, int32_t err_cap) {
    if (!endpoint || endpoint_len <= 0 || memchr(endpoint, 0, (size_t)endpoint_len)) {
        set_errk(err_buf, err_cap, PION_IOERR_INVALID_INPUT, 0, "%s: empty endpoint or endpoint with NUL", op);
        return NULL;
    }
    const char *name = endpoint;
    size_t name_len = (size_t)endpoint_len;
    if (is_pipe_prefix(endpoint, (size_t)endpoint_len)) {
        name = endpoint + 9;
        name_len = (size_t)endpoint_len - 9;
    } else if (endpoint[0] == '\\' || endpoint[0] == '/') {
        set_errk(err_buf, err_cap, PION_IOERR_INVALID_INPUT, 0,
                 "%s: invalid pipe endpoint prefix (expected \\\\.\\pipe\\<name> or <name>)", op);
        return NULL;
    }
    if (name_len == 0) {
        set_errk(err_buf, err_cap, PION_IOERR_INVALID_INPUT, 0, "%s: empty pipe name", op);
        return NULL;
    }
    for (size_t i = 0; i < name_len; i++) {
        if (name[i] == '\\' || name[i] == '/') {
            set_errk(err_buf, err_cap, PION_IOERR_INVALID_INPUT, 0,
                     "%s: pipe name must not contain path separators", op);
            return NULL;
        }
    }
    if ((name_len == 1 && name[0] == '.') || (name_len == 2 && name[0] == '.' && name[1] == '.')) {
        set_errk(err_buf, err_cap, PION_IOERR_INVALID_INPUT, 0, "%s: invalid pipe name", op);
        return NULL;
    }
    const char prefix[] = "\\\\.\\pipe\\";
    size_t full_len = (sizeof(prefix) - 1) + name_len;
    char *full_utf8 = (char *)malloc(full_len + 1);
    if (!full_utf8) {
        set_errk(err_buf, err_cap, PION_IOERR_OUT_OF_MEMORY, ERROR_NOT_ENOUGH_MEMORY, "%s: out of memory", op);
        return NULL;
    }
    memcpy(full_utf8, prefix, sizeof(prefix) - 1);
    memcpy(full_utf8 + (sizeof(prefix) - 1), name, name_len);
    full_utf8[full_len] = '\0';
    WCHAR *wpipe = utf8_to_wide(full_utf8);
    free(full_utf8);
    if (!wpipe) {
        set_errk(err_buf, err_cap, PION_IOERR_INVALID_INPUT, ERROR_NO_UNICODE_TRANSLATION,
                 "%s: endpoint is not valid UTF-8", op);
        return NULL;
    }
    if (wcslen(wpipe) > 256) {
        free(wpipe);
        set_errk(err_buf, err_cap, PION_IOERR_INVALID_INPUT, 0,
                 "%s: pipe name exceeds 256 UTF-16 characters", op);
        return NULL;
    }
    return wpipe;
}

/* Creates a named pipe instance with a strict private DACL
 * (current process TokenUser SID + LocalSystem only:
 * O:<UserSid>D:P(A;;GA;;;<UserSid>)(A;;GA;;;SY)) and PIPE_REJECT_REMOTE_CLIENTS.
 * Fails closed if advapi32/TokenUser/SDDL fails. */
static HANDLE create_pipe_instance(const WCHAR *wpipe, int first_instance, DWORD *err_out, int *sd_failed_out) {
    *err_out = 0;
    *sd_failed_out = 0;
    PSECURITY_DESCRIPTOR sd = NULL;
    if (!pion_win_sddl_alloc_sd(0, &sd, err_out)) {
        *sd_failed_out = 1;
        return INVALID_HANDLE_VALUE;
    }
    SECURITY_ATTRIBUTES sa;
    memset(&sa, 0, sizeof(sa));
    sa.nLength = sizeof(sa);
    sa.lpSecurityDescriptor = sd;
    sa.bInheritHandle = FALSE;
    DWORD open_mode = PIPE_ACCESS_DUPLEX | FILE_FLAG_OVERLAPPED;
    if (first_instance) open_mode |= FILE_FLAG_FIRST_PIPE_INSTANCE;
    DWORD pipe_mode = PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS;
    HANDLE h = CreateNamedPipeW(wpipe, open_mode, pipe_mode, PIPE_UNLIMITED_INSTANCES, 65536, 65536, 0, &sa);
    DWORD ce = (h == INVALID_HANDLE_VALUE) ? GetLastError() : 0;
    LocalFree(sd);
    if (h == INVALID_HANDLE_VALUE) *err_out = ce;
    return h;
}

int64_t pion_dial_local_listen(const char *endpoint, int32_t endpoint_len,
                               char *err_buf, int32_t err_cap) {
    WCHAR *wpipe = normalize_pipe_name(endpoint, endpoint_len, "local_listen", err_buf, err_cap);
    if (!wpipe) return -1;
    DWORD e = 0;
    int sd_fail = 0;
    HANDLE h = create_pipe_instance(wpipe, 1, &e, &sd_fail);
    if (h == INVALID_HANDLE_VALUE) {
        free(wpipe);
        char t[600];
        win_err_text(e, t, sizeof(t));
        /* FILE_FLAG_FIRST_PIPE_INSTANCE fails with ERROR_ACCESS_DENIED when an
         * instance of the named pipe already exists (never misclassify SD errors). */
        int32_t kind = (!sd_fail && (e == ERROR_ACCESS_DENIED || e == ERROR_ALREADY_EXISTS || e == ERROR_PIPE_BUSY))
                           ? PION_IOERR_ALREADY_EXISTS
                           : pion_ioerr_kind_from_win32((uint32_t)e);
        set_errk(err_buf, err_cap, kind, (int64_t)e, "local_listen failed: %s", t);
        return -1;
    }
    PionLocalListener *lst = (PionLocalListener *)malloc(sizeof(PionLocalListener));
    if (!lst) {
        CloseHandle(h);
        free(wpipe);
        set_errk(err_buf, err_cap, PION_IOERR_OUT_OF_MEMORY, ERROR_NOT_ENOUGH_MEMORY,
                 "local_listen: out of memory");
        return -1;
    }
    lst->pipe_name = wpipe;
    lst->pending = h;
    return (int64_t)(uintptr_t)lst;
}

int64_t pion_dial_local_accept(int64_t listener_handle, int32_t timeout_ms,
                               char *err_buf, int32_t err_cap) {
    if (listener_handle == -1 || listener_handle == 0) {
        set_errk(err_buf, err_cap, PION_IOERR_INVALID_INPUT, 0, "local_accept: invalid listener handle");
        return -1;
    }
    PionLocalListener *lst = (PionLocalListener *)(uintptr_t)listener_handle;
    int64_t deadline = timeout_ms > 0 ? now_us() + (int64_t)timeout_ms * 1000 : 0;
    for (;;) {
        if (deadline && now_us() >= deadline) {
            set_errk(err_buf, err_cap, PION_IOERR_TIMED_OUT, WAIT_TIMEOUT,
                     "local_accept timed out after %d ms", (int)timeout_ms);
            return -1;
        }
        if (lst->pending == INVALID_HANDLE_VALUE) {
            DWORD pe = 0;
            int sd_fail = 0;
            lst->pending = create_pipe_instance(lst->pipe_name, 0, &pe, &sd_fail);
            if (lst->pending == INVALID_HANDLE_VALUE) {
                char t[600];
                win_err_text(pe, t, sizeof(t));
                set_errk(err_buf, err_cap, pion_ioerr_kind_from_win32((uint32_t)pe), (int64_t)pe,
                         "local_accept: %s failed: %s", sd_fail ? "security descriptor" : "CreateNamedPipeW", t);
                return -1;
            }
        }
        HANDLE h = lst->pending;
        HANDLE ev = CreateEventW(NULL, TRUE, FALSE, NULL);
        if (!ev) {
            DWORD e = GetLastError();
            char t[600];
            win_err_text(e, t, sizeof(t));
            set_errk(err_buf, err_cap, pion_ioerr_kind_from_win32((uint32_t)e), (int64_t)e,
                     "local_accept: CreateEventW failed: %s", t);
            return -1;
        }
        OVERLAPPED ov;
        memset(&ov, 0, sizeof(ov));
        ov.hEvent = ev;
        BOOL ok = ConnectNamedPipe(h, &ov);
        if (!ok) {
            DWORD e = GetLastError();
            if (e == ERROR_PIPE_CONNECTED) {
                /* Client already connected between CreateNamedPipeW and ConnectNamedPipe. */
            } else if (e == ERROR_NO_DATA) {
                /* Client connected and disconnected before ConnectNamedPipe.
                 * If unread bytes remain in the pipe buffer, hand out `h` so
                 * the caller can drain them before observing EOF; otherwise
                 * recycle or replace the instance and keep waiting. */
                DWORD avail = 0;
                if (!PeekNamedPipe(h, NULL, 0, NULL, &avail, NULL) || avail == 0) {
                    CloseHandle(ev);
                    if (!DisconnectNamedPipe(h)) {
                        CloseHandle(h);
                        lst->pending = INVALID_HANDLE_VALUE;
                    }
                    continue;
                }
            } else if (e == ERROR_IO_PENDING) {
                DWORD wr = WAIT_FAILED;
                for (;;) {
                    DWORD wait_ms = INFINITE;
                    if (deadline) {
                        int64_t now = now_us();
                        if (now >= deadline) {
                            wr = WAIT_TIMEOUT;
                            break;
                        }
                        wait_ms = (DWORD)dial_wait_ms_ceil(deadline - now);
                    }
                    wr = WaitForSingleObject(ev, wait_ms);
                    if (wr == WAIT_TIMEOUT && deadline && now_us() < deadline) {
                        continue;
                    }
                    break;
                }
                if (wr == WAIT_OBJECT_0) {
                    DWORD transferred = 0;
                    if (!GetOverlappedResult(h, &ov, &transferred, TRUE)) {
                        DWORD ge = GetLastError();
                        CloseHandle(ev);
                        if (ge == ERROR_NO_DATA) {
                            if (!DisconnectNamedPipe(h)) {
                                CloseHandle(h);
                                lst->pending = INVALID_HANDLE_VALUE;
                            }
                            continue;
                        }
                        CloseHandle(h);
                        lst->pending = INVALID_HANDLE_VALUE;
                        char t[600];
                        win_err_text(ge, t, sizeof(t));
                        set_errk(err_buf, err_cap, pion_ioerr_kind_from_win32((uint32_t)ge), (int64_t)ge,
                                 "local_accept failed: %s", t);
                        return -1;
                    }
                } else if (wr == WAIT_TIMEOUT) {
                    (void)CancelIoEx(h, &ov);
                    DWORD transferred = 0;
                    BOOL got = GetOverlappedResult(h, &ov, &transferred, TRUE);
                    DWORD ge = got ? 0 : GetLastError();
                    CloseHandle(ev);
                    if (!got) {
                        if (ge == ERROR_OPERATION_ABORTED) {
                            set_errk(err_buf, err_cap, PION_IOERR_TIMED_OUT, WAIT_TIMEOUT,
                                     "local_accept timed out after %d ms", (int)timeout_ms);
                            return -1;
                        }
                        if (ge == ERROR_NO_DATA) {
                            if (!DisconnectNamedPipe(h)) {
                                CloseHandle(h);
                                lst->pending = INVALID_HANDLE_VALUE;
                            }
                            continue;
                        }
                        CloseHandle(h);
                        lst->pending = INVALID_HANDLE_VALUE;
                        char t[600];
                        win_err_text(ge, t, sizeof(t));
                        set_errk(err_buf, err_cap, pion_ioerr_kind_from_win32((uint32_t)ge), (int64_t)ge,
                                 "local_accept failed: %s", t);
                        return -1;
                    }
                    /* Connected just before CancelIoEx took effect: hand out `h`. */
                    ev = NULL;
                } else {
                    DWORD we = GetLastError();
                    (void)CancelIoEx(h, &ov);
                    DWORD transferred = 0;
                    (void)GetOverlappedResult(h, &ov, &transferred, TRUE);
                    CloseHandle(ev);
                    CloseHandle(h);
                    lst->pending = INVALID_HANDLE_VALUE;
                    char t[600];
                    win_err_text(we, t, sizeof(t));
                    set_errk(err_buf, err_cap, pion_ioerr_kind_from_win32((uint32_t)we), (int64_t)we,
                             "local_accept wait failed: %s", t);
                    return -1;
                }
            } else {
                CloseHandle(ev);
                CloseHandle(h);
                lst->pending = INVALID_HANDLE_VALUE;
                char t[600];
                win_err_text(e, t, sizeof(t));
                set_errk(err_buf, err_cap, pion_ioerr_kind_from_win32((uint32_t)e), (int64_t)e,
                         "local_accept failed: %s", t);
                return -1;
            }
        }
        if (ev) CloseHandle(ev);
        /* Immediately pre-create the next pipe instance (without FIRST_PIPE_INSTANCE,
         * still enforcing PIPE_REJECT_REMOTE_CLIENTS + private DACL) so concurrent
         * clients never hit an ERROR_FILE_NOT_FOUND gap. */
        DWORD next_err = 0;
        int next_sd_fail = 0;
        lst->pending = create_pipe_instance(lst->pipe_name, 0, &next_err, &next_sd_fail);
        return (int64_t)(intptr_t)h;
    }
}

int64_t pion_dial_local_connect(const char *endpoint, int32_t endpoint_len, int32_t timeout_ms,
                                char *err_buf, int32_t err_cap) {
    WCHAR *wpipe = normalize_pipe_name(endpoint, endpoint_len, "local_connect", err_buf, err_cap);
    if (!wpipe) return -1;
    int64_t deadline = timeout_ms > 0 ? now_us() + (int64_t)timeout_ms * 1000 : 0;
    for (;;) {
        HANDLE h = CreateFileW(wpipe, GENERIC_READ | GENERIC_WRITE, 0, NULL, OPEN_EXISTING,
                               FILE_FLAG_OVERLAPPED | SECURITY_SQOS_PRESENT | SECURITY_IDENTIFICATION, NULL);
        if (h != INVALID_HANDLE_VALUE) {
            free(wpipe);
            return (int64_t)(intptr_t)h;
        }
        DWORD e = GetLastError();
        if (e == ERROR_PIPE_BUSY) {
            DWORD wait_slice = NMPWAIT_WAIT_FOREVER;
            if (deadline) {
                int64_t now = now_us();
                if (now >= deadline) {
                    free(wpipe);
                    set_errk(err_buf, err_cap, PION_IOERR_TIMED_OUT, WAIT_TIMEOUT,
                             "local_connect timed out after %d ms", (int)timeout_ms);
                    return -1;
                }
                int rem_ms = dial_wait_ms_ceil(deadline - now);
                wait_slice = rem_ms > 1000 ? 1000 : (DWORD)rem_ms;
                /* 1 equals NMPWAIT_NOWAIT in Win32; clamp to >= 2 to avoid busy-spin. */
                if (wait_slice < 2) wait_slice = 2;
            }
            if (!WaitNamedPipeW(wpipe, wait_slice)) {
                DWORD we = GetLastError();
                if (we == ERROR_SEM_TIMEOUT && deadline) continue;
                free(wpipe);
                char t[600];
                win_err_text(we, t, sizeof(t));
                set_errk(err_buf, err_cap, pion_ioerr_kind_from_win32((uint32_t)we), (int64_t)we,
                         "local_connect WaitNamedPipeW failed: %s", t);
                return -1;
            }
            continue;
        }
        free(wpipe);
        char t[600];
        win_err_text(e, t, sizeof(t));
        set_errk(err_buf, err_cap, pion_ioerr_kind_from_win32((uint32_t)e), (int64_t)e,
                 "local_connect failed: %s", t);
        return -1;
    }
}

int32_t pion_dial_local_read(int64_t conn_handle, void *buf, int32_t max_bytes, int32_t timeout_ms,
                             char *err_buf, int32_t err_cap) {
    if (conn_handle == -1 || conn_handle == 0) {
        set_errk(err_buf, err_cap, PION_IOERR_INVALID_INPUT, 0, "local_read: invalid connection handle");
        return -1;
    }
    if (!buf || max_bytes <= 0) {
        set_errk(err_buf, err_cap, PION_IOERR_INVALID_INPUT, 0, "local_read: max_bytes must be > 0");
        return -1;
    }
    HANDLE h = (HANDLE)(intptr_t)conn_handle;
    int64_t deadline = timeout_ms > 0 ? now_us() + (int64_t)timeout_ms * 1000 : 0;
    for (;;) {
        if (deadline && now_us() >= deadline) {
            set_errk(err_buf, err_cap, PION_IOERR_TIMED_OUT, WAIT_TIMEOUT,
                     "local_read timed out after %d ms", (int)timeout_ms);
            return -2;
        }
        HANDLE ev = CreateEventW(NULL, TRUE, FALSE, NULL);
        if (!ev) {
            DWORD e = GetLastError();
            char t[600];
            win_err_text(e, t, sizeof(t));
            set_errk(err_buf, err_cap, pion_ioerr_kind_from_win32((uint32_t)e), (int64_t)e,
                     "local_read: CreateEventW failed: %s", t);
            return -1;
        }
        OVERLAPPED ov;
        memset(&ov, 0, sizeof(ov));
        ov.hEvent = ev;
        DWORD got = 0;
        BOOL ok = ReadFile(h, buf, (DWORD)max_bytes, &got, &ov);
        if (ok) {
            CloseHandle(ev);
            /* Only ERROR_BROKEN_PIPE / ERROR_PIPE_NOT_CONNECTED signals EOF;
             * a 0-byte ReadFile completion reflects a 0-byte peer write. */
            if (got > 0) return (int32_t)got;
            continue;
        }
        DWORD e = GetLastError();
        if (e == ERROR_BROKEN_PIPE || e == ERROR_PIPE_NOT_CONNECTED) {
            CloseHandle(ev);
            return 0;
        }
        if (e != ERROR_IO_PENDING) {
            CloseHandle(ev);
            char t[600];
            win_err_text(e, t, sizeof(t));
            set_errk(err_buf, err_cap, pion_ioerr_kind_from_win32((uint32_t)e), (int64_t)e,
                     "local_read failed: %s", t);
            return -1;
        }
        DWORD wr = WAIT_FAILED;
        for (;;) {
            DWORD wait_ms = INFINITE;
            if (deadline) {
                int64_t now = now_us();
                if (now >= deadline) {
                    wr = WAIT_TIMEOUT;
                    break;
                }
                wait_ms = (DWORD)dial_wait_ms_ceil(deadline - now);
            }
            wr = WaitForSingleObject(ev, wait_ms);
            if (wr == WAIT_TIMEOUT && deadline && now_us() < deadline) {
                continue;
            }
            break;
        }
        if (wr == WAIT_OBJECT_0) {
            BOOL res = GetOverlappedResult(h, &ov, &got, TRUE);
            DWORD ge = res ? 0 : GetLastError();
            CloseHandle(ev);
            if (res) {
                if (got > 0) return (int32_t)got;
                continue;
            }
            if (ge == ERROR_BROKEN_PIPE || ge == ERROR_PIPE_NOT_CONNECTED) return 0;
            char t[600];
            win_err_text(ge, t, sizeof(t));
            set_errk(err_buf, err_cap, pion_ioerr_kind_from_win32((uint32_t)ge), (int64_t)ge,
                     "local_read failed: %s", t);
            return -1;
        }
        if (wr == WAIT_TIMEOUT) {
            (void)CancelIoEx(h, &ov);
            BOOL res = GetOverlappedResult(h, &ov, &got, TRUE);
            DWORD ge = res ? 0 : GetLastError();
            CloseHandle(ev);
            if (res) {
                if (got > 0) return (int32_t)got;
                continue;
            }
            if (ge == ERROR_BROKEN_PIPE || ge == ERROR_PIPE_NOT_CONNECTED) return 0;
            if (ge == ERROR_OPERATION_ABORTED) {
                set_errk(err_buf, err_cap, PION_IOERR_TIMED_OUT, WAIT_TIMEOUT,
                         "local_read timed out after %d ms", (int)timeout_ms);
                return -2;
            }
            char t[600];
            win_err_text(ge, t, sizeof(t));
            set_errk(err_buf, err_cap, pion_ioerr_kind_from_win32((uint32_t)ge), (int64_t)ge,
                     "local_read failed: %s", t);
            return -1;
        }
        DWORD we = GetLastError();
        (void)CancelIoEx(h, &ov);
        (void)GetOverlappedResult(h, &ov, &got, TRUE);
        CloseHandle(ev);
        char t[600];
        win_err_text(we, t, sizeof(t));
        set_errk(err_buf, err_cap, pion_ioerr_kind_from_win32((uint32_t)we), (int64_t)we,
                 "local_read wait failed: %s", t);
        return -1;
    }
}

int32_t pion_dial_local_write(int64_t conn_handle, const void *buf, int32_t len,
                              char *err_buf, int32_t err_cap) {
    if (conn_handle == -1 || conn_handle == 0) {
        set_errk(err_buf, err_cap, PION_IOERR_INVALID_INPUT, 0, "local_write: invalid connection handle");
        return -1;
    }
    if (len < 0 || (len > 0 && !buf)) {
        set_errk(err_buf, err_cap, PION_IOERR_INVALID_INPUT, 0, "local_write: invalid buffer or length");
        return -1;
    }
    if (len == 0) return 0;
    HANDLE h = (HANDLE)(intptr_t)conn_handle;
    HANDLE ev = CreateEventW(NULL, TRUE, FALSE, NULL);
    if (!ev) {
        DWORD e = GetLastError();
        char t[600];
        win_err_text(e, t, sizeof(t));
        set_errk(err_buf, err_cap, pion_ioerr_kind_from_win32((uint32_t)e), (int64_t)e,
                 "local_write: CreateEventW failed: %s", t);
        return -1;
    }
    OVERLAPPED ov;
    memset(&ov, 0, sizeof(ov));
    ov.hEvent = ev;
    DWORD written = 0;
    BOOL ok = WriteFile(h, buf, (DWORD)len, &written, &ov);
    if (ok) {
        CloseHandle(ev);
        return (int32_t)written;
    }
    DWORD e = GetLastError();
    if (e == ERROR_IO_PENDING) {
        BOOL res = GetOverlappedResult(h, &ov, &written, TRUE);
        DWORD ge = res ? 0 : GetLastError();
        CloseHandle(ev);
        if (res) return (int32_t)written;
        char t[600];
        win_err_text(ge, t, sizeof(t));
        int32_t kind = (ge == ERROR_PIPE_NOT_CONNECTED)
                           ? PION_IOERR_BROKEN_PIPE
                           : pion_ioerr_kind_from_win32((uint32_t)ge);
        set_errk(err_buf, err_cap, kind, (int64_t)ge, "local_write failed: %s", t);
        return -1;
    }
    CloseHandle(ev);
    char t[600];
    win_err_text(e, t, sizeof(t));
    int32_t kind = (e == ERROR_PIPE_NOT_CONNECTED)
                       ? PION_IOERR_BROKEN_PIPE
                       : pion_ioerr_kind_from_win32((uint32_t)e);
    set_errk(err_buf, err_cap, kind, (int64_t)e, "local_write failed: %s", t);
    return -1;
}

int32_t pion_dial_local_write_all(int64_t conn_handle, const void *buf, int32_t len,
                                  char *err_buf, int32_t err_cap) {
    if (conn_handle == -1 || conn_handle == 0) {
        set_errk(err_buf, err_cap, PION_IOERR_INVALID_INPUT, 0, "local_write_all: invalid connection handle");
        return -1;
    }
    if (len < 0 || (len > 0 && !buf)) {
        set_errk(err_buf, err_cap, PION_IOERR_INVALID_INPUT, 0, "local_write_all: invalid buffer or length");
        return -1;
    }
    const uint8_t *p = (const uint8_t *)buf;
    int32_t off = 0;
    while (off < len) {
        int32_t n = pion_dial_local_write(conn_handle, p + off, len - off, err_buf, err_cap);
        if (n < 0) return -1;
        if (n == 0) {
            set_errk(err_buf, err_cap, PION_IOERR_BROKEN_PIPE, ERROR_BROKEN_PIPE,
                     "local_write_all: write returned 0 bytes");
            return -1;
        }
        off += n;
    }
    return 0;
}

void pion_dial_local_close(int64_t conn_handle) {
    if (conn_handle != -1 && conn_handle != 0) {
        CloseHandle((HANDLE)(intptr_t)conn_handle);
    }
}

void pion_dial_local_listener_close(int64_t listener_handle) {
    if (listener_handle != -1 && listener_handle != 0) {
        PionLocalListener *lst = (PionLocalListener *)(uintptr_t)listener_handle;
        if (lst->pending != INVALID_HANDLE_VALUE) {
            CloseHandle(lst->pending);
        }
        free(lst->pipe_name);
        free(lst);
    }
}

/* "<text> (wsaerr=N)" for a Winsock / Win32 error code, as UTF-8. */
static void win_err_text(DWORD err, char *out, size_t cap) {
    WCHAR wmsg[256];
    DWORD n = FormatMessageW(FORMAT_MESSAGE_FROM_SYSTEM | FORMAT_MESSAGE_IGNORE_INSERTS, NULL, err, 0, wmsg,
                             (DWORD)(sizeof(wmsg) / sizeof(wmsg[0])), NULL);
    while (n > 0 && (wmsg[n - 1] == L'\r' || wmsg[n - 1] == L'\n' || wmsg[n - 1] == L' ' || wmsg[n - 1] == L'.')) {
        wmsg[--n] = L'\0';
    }
    char umsg[512];
    if (n > 0 && WideCharToMultiByte(CP_UTF8, 0, wmsg, -1, umsg, (int)sizeof(umsg), NULL, NULL) > 0) {
        snprintf(out, cap, "%s (wsaerr=%lu)", umsg, (unsigned long)err);
    } else {
        snprintf(out, cap, "wsaerr=%lu", (unsigned long)err);
    }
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

char *pion_dial_resolve_host(const char *host, int32_t host_len, int32_t *len_out,
                             char *err_buf, int32_t err_cap) {
    if (!host || host_len <= 0 || strlen(host) != (size_t)host_len) {
        set_errk(err_buf, err_cap, PION_IOERR_INVALID_INPUT, 0, "resolve_host: empty host or host with NUL");
        return NULL;
    }
    WSADATA wsa;
    int ws = WSAStartup(MAKEWORD(2, 2), &wsa);
    if (ws != 0) {
        char t[600];
        win_err_text((DWORD)ws, t, sizeof(t));
        set_errk(err_buf, err_cap, pion_ioerr_kind_from_win32((uint32_t)ws), ws, "resolve_host: WSAStartup: %s", t);
        return NULL;
    }
    WCHAR *whost = utf8_to_wide(host);
    if (!whost) {
        set_errk(err_buf, err_cap, PION_IOERR_INVALID_INPUT, 0, "resolve_host: host is not valid UTF-8");
        WSACleanup();
        return NULL;
    }
    ADDRINFOW hints;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    hints.ai_protocol = IPPROTO_TCP;
    ADDRINFOW *res = NULL;
    int gai = GetAddrInfoW(whost, NULL, &hints, &res);
    free(whost);
    char *buf = NULL;
    if (gai == 0) gai = dial_numeric_hosts(res, &buf, len_out);
    if (gai != 0) {
        char t[600];
        win_err_text((DWORD)gai, t, sizeof(t));
        set_errk(err_buf, err_cap, pion_ioerr_kind_from_gai(gai, 0), gai, "resolve_host %s: %s", host, t);
    }
    if (res) FreeAddrInfoW(res);
    WSACleanup();
    return buf;
}

/* Returns a connected blocking, non-inheritable socket with TCP_NODELAY, -2
 * when `timeout_ms` (> 0) elapsed, or -1 with a message in `err_buf`. Every
 * address is tried in order under one shared deadline; `timeout_ms <= 0`
 * waits as long as the OS does. */
static int dial_woken(int wake_fd);

static int32_t dial_tcp_connect(const char *host, int32_t host_len, int32_t port, int32_t timeout_ms,
                             int32_t wake_fd, char *err_buf, int32_t err_cap) {
    if (!host || host_len <= 0 || strlen(host) != (size_t)host_len) {
        set_errk(err_buf, err_cap, PION_IOERR_INVALID_INPUT, 0, "connect: empty host or host with NUL");
        return -1;
    }
    if (port < 1 || port > 65535) {
        set_errk(err_buf, err_cap, PION_IOERR_INVALID_INPUT, 0, "connect to %s:%d: invalid port", host, (int)port);
        return -1;
    }
    WCHAR *whost = utf8_to_wide(host);
    if (!whost) {
        set_errk(err_buf, err_cap, PION_IOERR_INVALID_INPUT, 0, "connect to %s:%d: host is not valid UTF-8", host, (int)port);
        return -1;
    }
    WSADATA wsa;
    int ws = WSAStartup(MAKEWORD(2, 2), &wsa);
    if (ws != 0) {
        free(whost);
        char t[600];
        win_err_text((DWORD)ws, t, sizeof(t));
        set_errk(err_buf, err_cap, pion_ioerr_kind_from_win32((uint32_t)ws), ws, "connect to %s:%d: WSAStartup: %s", host,
                 (int)port, t);
        return -1;
    }
    if (dial_woken(wake_fd)) {
        free(whost);
        set_errk(err_buf, err_cap, PION_IOERR_INTERRUPTED, 0, "connect cancelled");
        return -1;
    }
    /* The deadline counts from the call: name resolution cannot be
     * interrupted and may overrun it, but the time it takes is spent. */
    int64_t deadline = timeout_ms > 0 ? now_us() + (int64_t)timeout_ms * 1000 : 0;
    WCHAR wport[16];
    _snwprintf(wport, sizeof(wport) / sizeof(wport[0]), L"%d", (int)port);
    wport[15] = L'\0';
    ADDRINFOW hints;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    hints.ai_protocol = IPPROTO_TCP;
    ADDRINFOW *res = NULL;
    int gai = GetAddrInfoW(whost, wport, &hints, &res);
    free(whost);
    if (gai != 0 || !res) {
        char t[600];
        DWORD ge = (DWORD)(gai != 0 ? gai : WSAHOST_NOT_FOUND);
        win_err_text(ge, t, sizeof(t));
        set_errk(err_buf, err_cap, pion_ioerr_kind_from_gai((int)ge, 0), (int64_t)ge,
                 "connect to %s:%d: cannot resolve host: %s", host, (int)port, t);
        if (res) FreeAddrInfoW(res);
        return -1;
    }
    size_t n = 0;
    for (ADDRINFOW *ai = res; ai; ai = ai->ai_next) n++;
    DialTarget *in = (DialTarget *)calloc(n * 2, sizeof(DialTarget));
    if (!in) {
        FreeAddrInfoW(res);
        set_errk(err_buf, err_cap, PION_IOERR_OUT_OF_MEMORY, ERROR_NOT_ENOUGH_MEMORY, "connect to %s:%d: out of memory",
                 host, (int)port);
        return -1;
    }
    size_t k = 0;
    for (ADDRINFOW *ai = res; ai; ai = ai->ai_next, k++) {
        in[k].addr = ai->ai_addr;
        in[k].addr_len = (int)ai->ai_addrlen;
        in[k].family = ai->ai_family;
        in[k].blackhole = 0;
    }
    pion_dial_interleave(in, n, in + n);
    DialResult r;
    int64_t fd = pion_dial_connect_targets_cancel(in + n, n, deadline, &r, wake_fd);
    free(in);
    FreeAddrInfoW(res);
    if (dial_woken(wake_fd)) {
        if (fd >= 0) closesocket((SOCKET)fd);
        set_errk(err_buf, err_cap, PION_IOERR_INTERRUPTED, 0, "connect cancelled");
        return -1;
    }
    if (fd >= 0) return (int32_t)fd;
    if (r.timed_out) {
        set_errk(err_buf, err_cap, PION_IOERR_TIMED_OUT, WSAETIMEDOUT, "connect to %s:%d timed out after %d ms", host,
                 (int)port, (int)timeout_ms);
        return -2;
    }
    char t[600];
    DWORD first_err = (DWORD)r.err;
    win_err_text(first_err, t, sizeof(t));
    set_errk(err_buf, err_cap, pion_ioerr_kind_from_win32(first_err), (int64_t)first_err, "connect to %s:%d failed: %s",
             host, (int)port, t);
    return -1;
}

int32_t pion_dial_tcp_connect_cancel(const char *host, int32_t host_len, int32_t port, int32_t timeout_ms,
                                    int32_t wake_fd, char *err_buf, int32_t err_cap) {
    return dial_tcp_connect(host, host_len, port, timeout_ms, wake_fd, err_buf, err_cap);
}

int32_t pion_dial_tcp_connect(const char *host, int32_t host_len, int32_t port, int32_t timeout_ms,
                             char *err_buf, int32_t err_cap) {
    return dial_tcp_connect(host, host_len, port, timeout_ms, -1, err_buf, err_cap);
}


/* ---- Happy Eyeballs core ------------------------------------------------- */

/* Monotonic microseconds (QueryPerformanceCounter): GetTickCount64 ticks in
 * 10-16 ms steps, which would let a deadline fire that much early. */
static int64_t now_us(void) {
    /* Read every time (cheap, constant after boot): a static cache would be
     * an unsynchronized write from concurrent first dials. */
    LARGE_INTEGER freq;
    QueryPerformanceFrequency(&freq);
    LARGE_INTEGER c;
    QueryPerformanceCounter(&c);
    return (int64_t)(c.QuadPart / freq.QuadPart) * 1000000 + (int64_t)(c.QuadPart % freq.QuadPart) * 1000000 / freq.QuadPart;
}

void pion_dial_interleave(const DialTarget *in, size_t n, DialTarget *out) {
    size_t o = 0, i6 = 0, i4 = 0;
    while (o < n) {
        while (i6 < n && in[i6].family != AF_INET6) i6++;
        if (i6 < n) out[o++] = in[i6++];
        if (o >= n) break;
        while (i4 < n && in[i4].family == AF_INET6) i4++;
        if (i4 < n) out[o++] = in[i4++];
    }
}

int64_t pion_dial_now_us(void) {
    return now_us();
}

#include "dial_win_connect.h"

#endif /* _WIN32 */
