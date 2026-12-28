/* std/tls test-only entries (Windows), linked only by `pionc test std/tls`
 * (`[link.test.windows]`). Exercises the WSAEADDRINUSE single-retry state
 * machine in `tls_win_connect.h` deterministically without sleep. */
#ifdef _WIN32

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>

#include <stdint.h>
#include <stdio.h>
#include <string.h>

extern void *pion_tls_connect_ex(
    const char *host,
    int32_t port,
    int32_t verify_cert,
    int32_t connect_timeout_ms,
    const char *alpn_csv,
    int32_t *out_fd,
    char *err_buf,
    int32_t err_cap);

typedef struct {
  int active;
  int sync_refusals;
  int async_refusals;
  int attempts;
  int closes;
} TlsTestHook;

static TlsTestHook g_tls_hook;

static void tls_hook_reset(void) {
  memset(&g_tls_hook, 0, sizeof(g_tls_hook));
}

static void tls_hook_set(int sync_ref, int async_ref) {
  tls_hook_reset();
  g_tls_hook.active = 1;
  g_tls_hook.sync_refusals = sync_ref;
  g_tls_hook.async_refusals = async_ref;
}

static void tls_hook_close_sock(SOCKET s) {
  if (g_tls_hook.active) {
    g_tls_hook.closes++;
  }
  closesocket(s);
}

static int tls_hook_connect_attempt(int *werr_out) {
  if (!g_tls_hook.active) {
    return 0;
  }
  g_tls_hook.attempts++;
  if (g_tls_hook.sync_refusals > 0) {
    g_tls_hook.sync_refusals--;
    *werr_out = WSAEADDRINUSE;
    return 1;
  }
  return 0;
}

static void tls_hook_async_soerr(int *soerr_inout) {
  if (g_tls_hook.active && *soerr_inout == 0 && g_tls_hook.async_refusals > 0) {
    g_tls_hook.async_refusals--;
    *soerr_inout = WSAEADDRINUSE;
  }
}

#define TLS_WIN_CLOSE_SOCK(s) tls_hook_close_sock(s)
#define TLS_WIN_HOOK_CONNECT_ATTEMPT(werr_out) tls_hook_connect_attempt(werr_out)
#define TLS_WIN_HOOK_ASYNC_SOERR(soerr_inout) tls_hook_async_soerr(&(soerr_inout))
#define TLS_WIN_CONNECT_ADDR_NAME tls_win_connect_addr_test
#define TLS_WIN_CONNECT_ADDRS_NAME tls_win_connect_addrs_test
#include "tls_win_connect.h"

static SOCKET open_loopback_listener(int32_t *port_out) {
  SOCKET s = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
  if (s == INVALID_SOCKET) return INVALID_SOCKET;
  struct sockaddr_in a;
  memset(&a, 0, sizeof(a));
  a.sin_family = AF_INET;
  a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  int len = (int)sizeof(a);
  if (bind(s, (struct sockaddr *)&a, len) != 0 ||
      listen(s, 64) != 0 ||
      getsockname(s, (struct sockaddr *)&a, &len) != 0) {
    closesocket(s);
    return INVALID_SOCKET;
  }
  *port_out = (int32_t)ntohs(a.sin_port);
  return s;
}

static int32_t proc_handles(void) {
  DWORD n = 0;
  return GetProcessHandleCount(GetCurrentProcess(), &n) ? (int32_t)n : -1;
}

int32_t pion_tls_test_win_addrinuse_retry(void) {
  int32_t rc = 0;
  int wsa_started = 0;
  SOCKET listener = INVALID_SOCKET;
  struct addrinfo *ai = NULL;
  struct addrinfo *ai_refused = NULL;

  WSADATA wsa;
  if (WSAStartup(MAKEWORD(2, 2), &wsa) != 0) return 1;
  wsa_started = 1;

  int32_t port = 0;
  listener = open_loopback_listener(&port);
  if (listener == INVALID_SOCKET) {
    rc = 2;
    goto out;
  }

  char port_str[16];
  snprintf(port_str, sizeof(port_str), "%d", (int)port);
  struct addrinfo hints;
  memset(&hints, 0, sizeof(hints));
  hints.ai_flags = AI_NUMERICHOST | AI_NUMERICSERV;
  hints.ai_family = AF_INET;
  hints.ai_socktype = SOCK_STREAM;
  if (getaddrinfo("127.0.0.1", port_str, &hints, &ai) != 0 || !ai ||
      getaddrinfo("127.0.0.1", "1", &hints, &ai_refused) != 0 || !ai_refused) {
    rc = 3;
    goto out;
  }

  /* Warm up sockets/handle table before recording baseline. */
  int timed_out = 0, last_wsa = 0;
  SOCKET warm = tls_win_connect_addr_test(ai, 5000, GetTickCount64() + 5000ULL, &timed_out, &last_wsa);
  if (warm == INVALID_SOCKET) {
    rc = 4;
    goto out;
  }
  closesocket(warm);
  int32_t h0 = proc_handles();

  static const struct {
    int32_t timeout_ms;
    int32_t sync;
    int32_t async;
    int32_t want_ok;
    int32_t want_attempts;
  } cases[] = {
      /* Blocking connect path (connect_timeout_ms == 0). */
      {0, 0, 0, 1, 1},
      {0, 1, 0, 1, 2},
      {0, 2, 0, 0, 2},
      /* Non-blocking timed connect path (sync + async share one retry budget). */
      {5000, 0, 0, 1, 1},
      {5000, 1, 0, 1, 2},
      {5000, 0, 1, 1, 2},
      {5000, 2, 0, 0, 2},
      {5000, 0, 2, 0, 2},
      {5000, 1, 1, 0, 2},
  };

  for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
    ULONGLONG dl = cases[i].timeout_ms > 0 ? (GetTickCount64() + (ULONGLONG)cases[i].timeout_ms) : 0ULL;
    tls_hook_set(cases[i].sync, cases[i].async);
    timed_out = 0;
    last_wsa = 0;
    SOCKET s = tls_win_connect_addr_test(ai, cases[i].timeout_ms, dl, &timed_out, &last_wsa);
    int32_t attempts = g_tls_hook.attempts;
    int32_t closes = g_tls_hook.closes;
    int32_t sync_left = g_tls_hook.sync_refusals;
    int32_t async_left = g_tls_hook.async_refusals;
    tls_hook_reset();
    int ok = (s != INVALID_SOCKET);
    if (ok != cases[i].want_ok ||
        timed_out != 0 ||
        attempts != cases[i].want_attempts ||
        sync_left != 0 || async_left != 0 ||
        closes != (ok ? attempts - 1 : attempts) ||
        (!ok && last_wsa != WSAEADDRINUSE)) {
      fprintf(stderr,
              "tls addrinuse case %zu failed: ok=%d to=%d wsa=%d attempts=%d closes=%d sync_left=%d async_left=%d\n",
              i, ok, timed_out, last_wsa, (int)attempts, (int)closes,
              (int)sync_left, (int)async_left);
      if (s != INVALID_SOCKET) closesocket(s);
      rc = 10 + (int32_t)i;
      goto out;
    }
    if (s != INVALID_SOCKET) closesocket(s);
  }

  /* Non-WSAEADDRINUSE error (refused port) is never retried. */
  tls_hook_set(0, 0);
  timed_out = 0;
  last_wsa = 0;
  SOCKET rfd = tls_win_connect_addr_test(ai_refused, 5000, GetTickCount64() + 5000ULL, &timed_out, &last_wsa);
  int32_t attempts = g_tls_hook.attempts;
  int32_t closes = g_tls_hook.closes;
  tls_hook_reset();
  if (rfd != INVALID_SOCKET || timed_out != 0 || last_wsa != WSAECONNREFUSED || attempts != 1 || closes != 1) {
    fprintf(stderr, "tls refused case failed: ok=%d to=%d wsa=%d attempts=%d closes=%d\n",
            rfd != INVALID_SOCKET, timed_out, last_wsa, (int)attempts, (int)closes);
    if (rfd != INVALID_SOCKET) closesocket(rfd);
    rc = 20;
    goto out;
  }

  /* Already-expired deadline returns timeout without opening a socket. */
  tls_hook_set(0, 0);
  timed_out = 0;
  last_wsa = 0;
  SOCKET tfd = tls_win_connect_addr_test(ai, 5000, GetTickCount64(), &timed_out, &last_wsa);
  attempts = g_tls_hook.attempts;
  closes = g_tls_hook.closes;
  tls_hook_reset();
  if (tfd != INVALID_SOCKET || timed_out != 1 || attempts != 0 || closes != 0) {
    fprintf(stderr, "tls expired deadline failed: ok=%d to=%d attempts=%d closes=%d\n",
            tfd != INVALID_SOCKET, timed_out, (int)attempts, (int)closes);
    if (tfd != INVALID_SOCKET) closesocket(tfd);
    rc = 21;
    goto out;
  }

  /* Multi-addrinfo list helper: exhausted budgets on single entry and fallback to second entry. */
  static const int32_t ex_cases[][2] = {{2, 0}, {0, 2}, {1, 1}};
  for (size_t i = 0; i < sizeof(ex_cases) / sizeof(ex_cases[0]); i++) {
    tls_hook_set(ex_cases[i][0], ex_cases[i][1]);
    timed_out = 0;
    last_wsa = 0;
    SOCKET s = tls_win_connect_addrs_test(ai, 5000, GetTickCount64() + 5000ULL, &timed_out, &last_wsa);
    attempts = g_tls_hook.attempts;
    closes = g_tls_hook.closes;
    int32_t sync_left = g_tls_hook.sync_refusals;
    int32_t async_left = g_tls_hook.async_refusals;
    tls_hook_reset();
    if (s != INVALID_SOCKET || timed_out != 0 || last_wsa != WSAEADDRINUSE ||
        attempts != 2 || closes != 2 || sync_left != 0 || async_left != 0) {
      fprintf(stderr,
              "tls addrs case %zu failed: ok=%d to=%d wsa=%d attempts=%d closes=%d sync_left=%d async_left=%d\n",
              i, s != INVALID_SOCKET, timed_out, last_wsa, (int)attempts, (int)closes,
              (int)sync_left, (int)async_left);
      if (s != INVALID_SOCKET) closesocket(s);
      rc = 30 + (int32_t)i;
      goto out;
    }
  }

  struct addrinfo a0 = *ai;
  struct addrinfo a1 = *ai;
  a0.ai_next = &a1;
  a1.ai_next = NULL;
  tls_hook_set(2, 0);
  timed_out = 0;
  last_wsa = 0;
  SOCKET pfd = tls_win_connect_addrs_test(&a0, 5000, GetTickCount64() + 5000ULL, &timed_out, &last_wsa);
  attempts = g_tls_hook.attempts;
  closes = g_tls_hook.closes;
  int32_t sync_left = g_tls_hook.sync_refusals;
  int32_t async_left = g_tls_hook.async_refusals;
  tls_hook_reset();
  if (pfd == INVALID_SOCKET || timed_out != 0 || attempts != 3 || closes != 2 ||
      sync_left != 0 || async_left != 0) {
    fprintf(stderr, "tls addrs fallback failed: ok=%d to=%d wsa=%d attempts=%d closes=%d\n",
            pfd != INVALID_SOCKET, timed_out, last_wsa, (int)attempts, (int)closes);
    if (pfd != INVALID_SOCKET) closesocket(pfd);
    rc = 33;
    goto out;
  }
  closesocket(pfd);

  int32_t h1 = proc_handles();
  if (h0 >= 0 && h1 != h0) {
    fprintf(stderr, "tls addrinuse leaked handles: %d -> %d\n", (int)h0, (int)h1);
    rc = 40;
    goto out;
  }

  /* End-to-end production pion_tls_connect_ex wiring (no hooks in prod TU). */
  int32_t out_fd = 0;
  char err_buf[256];
  err_buf[0] = '\0';
  void *h = pion_tls_connect_ex("127.0.0.1", 1, 1, 5000, NULL, &out_fd, err_buf, (int32_t)sizeof(err_buf));
  if (h != NULL || out_fd != -1 || strstr(err_buf, "WSA error 10061") == NULL) {
    fprintf(stderr, "tls prod connect_ex refused failed: h=%p fd=%d err=%s\n", h, (int)out_fd, err_buf);
    rc = 41;
    goto out;
  }

out:
  tls_hook_reset();
  if (ai) freeaddrinfo(ai);
  if (ai_refused) freeaddrinfo(ai_refused);
  if (listener != INVALID_SOCKET) closesocket(listener);
  if (wsa_started) WSACleanup();
  return rc;
}

#endif /* _WIN32 */
