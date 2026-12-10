/* std/dial Windows glue (MSVC, MinGW-w64 and arm64 Windows; kernel32 +
 * ws2_32 + CRT only): TCP connect with a deadline over every address
 * `GetAddrInfoW` returns (IPv4 and IPv6). Linked only into programs that
 * import `dial` (`[link.windows] c_sources`). */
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

#include "pion_ioerr.h"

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

/* The error reported when every address failed is the first one (Go's
 * rule): `first_err` keeps it, later failures are ignored. */
#define NOTE_ERR(e) \
    do { \
        if (!first_err) first_err = (e); \
    } while (0)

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

/* Returns a connected blocking, non-inheritable socket with TCP_NODELAY, -2
 * when `timeout_ms` (> 0) elapsed, or -1 with a message in `err_buf`. Every
 * address is tried in order under one shared deadline; `timeout_ms <= 0`
 * waits as long as the OS does. */
int32_t pion_dial_tcp_connect(const char *host, int32_t host_len, int32_t port, int32_t timeout_ms,
                             char *err_buf, int32_t err_cap) {
    if (!host || host_len <= 0 || strlen(host) != (size_t)host_len) {
        set_errk(err_buf, err_cap, PION_IOERR_INVALID_INPUT, 0, "connect: empty host or host with NUL");
        return -1;
    }
    if (port < 1 || port > 65535) {
        set_errk(err_buf, err_cap, PION_IOERR_INVALID_INPUT, 0, "connect to %s:%d: invalid port", host, (int)port);
        return -1;
    }
    WSADATA wsa;
    int ws = WSAStartup(MAKEWORD(2, 2), &wsa);
    if (ws != 0) {
        char t[600];
        win_err_text((DWORD)ws, t, sizeof(t));
        set_errk(err_buf, err_cap, pion_ioerr_kind_from_win32((uint32_t)ws), ws, "connect to %s:%d: WSAStartup: %s", host,
                 (int)port, t);
        return -1;
    }
    WCHAR *whost = utf8_to_wide(host);
    if (!whost) {
        set_errk(err_buf, err_cap, PION_IOERR_INVALID_INPUT, 0, "connect to %s:%d: host is not valid UTF-8", host, (int)port);
        return -1;
    }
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
    ULONGLONG deadline = timeout_ms > 0 ? GetTickCount64() + (ULONGLONG)timeout_ms : 0;
    DWORD first_err = 0;
    SOCKET fd = INVALID_SOCKET;
    int timed_out = 0;
    for (ADDRINFOW *ai = res; ai && fd == INVALID_SOCKET && !timed_out; ai = ai->ai_next) {
        /* Each address gets an even share of what is left (the last one all
         * of it): Windows retries a refused connect for about 2 s, so a
         * refused IPv6 `localhost` must not use up the deadline before
         * 127.0.0.1 is tried. */
        ULONGLONG addr_deadline = 0;
        if (deadline) {
            ULONGLONG now = GetTickCount64();
            if (now >= deadline) {
                timed_out = 1;
                break;
            }
            ULONGLONG left = deadline - now;
            ULONGLONG addrs = 0;
            for (ADDRINFOW *r = ai; r; r = r->ai_next) addrs++;
            ULONGLONG share = left / addrs;
            addr_deadline = now + share;
        }
        SOCKET s = WSASocketW(ai->ai_family, SOCK_STREAM, IPPROTO_TCP, NULL, 0, WSA_FLAG_OVERLAPPED | WSA_FLAG_NO_HANDLE_INHERIT);
        if (s == INVALID_SOCKET) {
            NOTE_ERR((DWORD)WSAGetLastError());
            continue;
        }
        u_long nb = 1;
        if (ioctlsocket(s, FIONBIO, &nb) != 0) {
            NOTE_ERR((DWORD)WSAGetLastError());
            closesocket(s);
            continue;
        }
        if (connect(s, ai->ai_addr, (int)ai->ai_addrlen) != 0) {
            int e = WSAGetLastError();
            if (e != WSAEWOULDBLOCK) {
                NOTE_ERR((DWORD)e);
                closesocket(s);
                continue;
            }
            /* select() reports a failed non-blocking connect in exceptfds on
             * every Windows version (WSAPoll did not before Windows 10 2004). */
            int wait_failed = 0;
            int addr_expired = 0;
            for (;;) {
                struct timeval tv;
                struct timeval *tvp = NULL;
                if (addr_deadline) {
                    ULONGLONG now = GetTickCount64();
                    if (now >= addr_deadline) {
                        addr_expired = 1;
                        break;
                    }
                    ULONGLONG left = addr_deadline - now;
                    tv.tv_sec = (long)(left / 1000);
                    tv.tv_usec = (long)((left % 1000) * 1000);
                    tvp = &tv;
                }
                fd_set wfds, efds;
                FD_ZERO(&wfds);
                FD_ZERO(&efds);
                FD_SET(s, &wfds);
                FD_SET(s, &efds);
                int sr = select(0, NULL, &wfds, &efds, tvp);
                if (sr > 0) break;
                if (sr == 0) {
                    addr_expired = 1;
                    break;
                }
                DWORD we = (DWORD)WSAGetLastError();
                if (we != WSAEINTR) {
                    NOTE_ERR(we);
                    wait_failed = 1;
                    break;
                }
            }
            if (addr_expired) {
                closesocket(s);
                if (GetTickCount64() >= deadline) {
                    timed_out = 1;
                    break;
                }
                NOTE_ERR(WSAETIMEDOUT);
                continue;
            }
            if (wait_failed) {
                /* The connect is still in progress: never hand it out. */
                closesocket(s);
                continue;
            }
            int soerr = 0;
            int sl = (int)sizeof(soerr);
            if (getsockopt(s, SOL_SOCKET, SO_ERROR, (char *)&soerr, &sl) != 0) soerr = WSAGetLastError();
            if (soerr != 0) {
                NOTE_ERR((DWORD)soerr);
                closesocket(s);
                continue;
            }
            /* Belt and braces: only a socket with a peer counts as connected. */
            struct sockaddr_storage peer;
            int pl = (int)sizeof(peer);
            if (getpeername(s, (struct sockaddr *)&peer, &pl) != 0) {
                NOTE_ERR((DWORD)WSAGetLastError());
                closesocket(s);
                continue;
            }
        }
        nb = 0;
        if (ioctlsocket(s, FIONBIO, &nb) != 0) {
            NOTE_ERR((DWORD)WSAGetLastError());
            closesocket(s);
            continue;
        }
        BOOL one = TRUE;
        (void)setsockopt(s, IPPROTO_TCP, TCP_NODELAY, (const char *)&one, (int)sizeof(one));
        fd = s;
    }
    FreeAddrInfoW(res);
    if (fd != INVALID_SOCKET) return (int32_t)fd;
    if (timed_out) {
        set_errk(err_buf, err_cap, PION_IOERR_TIMED_OUT, WSAETIMEDOUT, "connect to %s:%d timed out after %d ms", host,
                 (int)port, (int)timeout_ms);
        return -2;
    }
    char t[600];
    if (!first_err) first_err = WSAECONNREFUSED;
    win_err_text(first_err, t, sizeof(t));
    set_errk(err_buf, err_cap, pion_ioerr_kind_from_win32(first_err), (int64_t)first_err, "connect to %s:%d failed: %s",
             host, (int)port, t);
    return -1;
}

#endif /* _WIN32 */
