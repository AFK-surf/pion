/* Windows TCP connect retry helpers shared between `tls_win.c` (production,
 * zero hooks) and `tls_test_win.c` (`[link.test.windows]`, optional
 * deterministic hook macros). Not compiled standalone. */
#ifndef PION_TLS_WIN_CONNECT_H
#define PION_TLS_WIN_CONNECT_H

#ifndef TLS_WIN_CLOSE_SOCK
#define TLS_WIN_CLOSE_SOCK(s) closesocket(s)
#endif
#ifndef TLS_WIN_HOOK_CONNECT_ATTEMPT
#define TLS_WIN_HOOK_CONNECT_ATTEMPT(werr_out) (0)
#endif
#ifndef TLS_WIN_HOOK_ASYNC_SOERR
#define TLS_WIN_HOOK_ASYNC_SOERR(soerr_inout) do { (void)(soerr_inout); } while (0)
#endif
#ifndef TLS_WIN_CONNECT_ADDR_NAME
#define TLS_WIN_CONNECT_ADDR_NAME tls_win_connect_addr
#endif
#ifndef TLS_WIN_CONNECT_ADDRS_NAME
#define TLS_WIN_CONNECT_ADDRS_NAME tls_win_connect_addrs
#endif

/* Windows can spuriously return WSAENOBUFS once when an ephemeral port
 * allocation wraps past an occupied port (e.g. 65534); retry once with no
 * wait so genuine exhaustion still surfaces WSAENOBUFS.
 *
 * Separately, when port 65534 is only in TIME_WAIT (no live socket), Windows
 * resets its ephemeral port counter automatically and can hand out port 49152
 * even when a TIME_WAIT tuple to the same destination already holds it;
 * connect() then fails with WSAEADDRINUSE (synchronously or via SO_ERROR), and
 * retrying on the same socket keeps failing with the same port. Closing it and
 * retrying once on a fresh socket obtains the next port. */
static int tls_win_connect_once(SOCKET s, const struct sockaddr *addr, int len) {
  int rc = connect(s, addr, len);
  if (rc != 0 && WSAGetLastError() == WSAENOBUFS) {
    rc = connect(s, addr, len);
  }
  return rc;
}

static int tls_win_connect_try(SOCKET s, const struct sockaddr *addr, int len, int *werr) {
  if (TLS_WIN_HOOK_CONNECT_ATTEMPT(werr)) {
    return SOCKET_ERROR;
  }
  if (tls_win_connect_once(s, addr, len) == 0) {
    *werr = 0;
    return 0;
  }
  *werr = WSAGetLastError();
  return SOCKET_ERROR;
}

/* Connects to one resolved addrinfo entry. Sync connect() and async SO_ERROR
 * share a single WSAEADDRINUSE retry on a fresh socket, preserving `deadline`. */
static SOCKET TLS_WIN_CONNECT_ADDR_NAME(
    const struct addrinfo *ai,
    int32_t connect_timeout_ms,
    ULONGLONG deadline,
    int *timed_out,
    int *last_wsa) {
  int retried_addrinuse = 0;
  for (;;) {
    ULONGLONG now = 0;
    if (connect_timeout_ms > 0) {
      now = GetTickCount64();
      if (now >= deadline) {
        *timed_out = 1;
        return INVALID_SOCKET;
      }
    }
    SOCKET s = socket(ai->ai_family, ai->ai_socktype, ai->ai_protocol);
    if (s == INVALID_SOCKET) {
      *last_wsa = WSAGetLastError();
      return INVALID_SOCKET;
    }
    if (connect_timeout_ms <= 0) {
      int werr = 0;
      if (tls_win_connect_try(s, ai->ai_addr, (int)ai->ai_addrlen, &werr) == 0) {
        return s;
      }
      *last_wsa = werr;
      TLS_WIN_CLOSE_SOCK(s);
      if (werr == WSAEADDRINUSE && !retried_addrinuse) {
        retried_addrinuse = 1;
        continue;
      }
      return INVALID_SOCKET;
    }
    u_long nb = 1;
    if (ioctlsocket(s, FIONBIO, &nb) != 0) {
      *last_wsa = WSAGetLastError();
      TLS_WIN_CLOSE_SOCK(s);
      return INVALID_SOCKET;
    }
    int werr = 0;
    if (tls_win_connect_try(s, ai->ai_addr, (int)ai->ai_addrlen, &werr) == 0) {
      nb = 0;
      if (ioctlsocket(s, FIONBIO, &nb) != 0) {
        *last_wsa = WSAGetLastError();
        TLS_WIN_CLOSE_SOCK(s);
        return INVALID_SOCKET;
      }
      return s;
    }
    if (werr != WSAEWOULDBLOCK && werr != WSAEINPROGRESS) {
      *last_wsa = werr;
      TLS_WIN_CLOSE_SOCK(s);
      if (werr == WSAEADDRINUSE && !retried_addrinuse) {
        retried_addrinuse = 1;
        continue;
      }
      return INVALID_SOCKET;
    }
    now = GetTickCount64();
    if (now >= deadline) {
      TLS_WIN_CLOSE_SOCK(s);
      *timed_out = 1;
      return INVALID_SOCKET;
    }
    ULONGLONG rem = deadline - now;
    fd_set wfds, efds;
    FD_ZERO(&wfds);
    FD_ZERO(&efds);
    FD_SET(s, &wfds);
    FD_SET(s, &efds);
    struct timeval tv;
    tv.tv_sec = (long)(rem / 1000ULL);
    tv.tv_usec = (long)((rem % 1000ULL) * 1000ULL);
    int sr = select(0, NULL, &wfds, &efds, &tv);
    if (sr == 0) {
      TLS_WIN_CLOSE_SOCK(s);
      *timed_out = 1;
      return INVALID_SOCKET;
    }
    if (sr < 0) {
      *last_wsa = WSAGetLastError();
      TLS_WIN_CLOSE_SOCK(s);
      return INVALID_SOCKET;
    }
    int so_err = 0;
    int slen = (int)sizeof(so_err);
    if (getsockopt(s, SOL_SOCKET, SO_ERROR, (char *)&so_err, &slen) != 0) {
      *last_wsa = WSAGetLastError();
      TLS_WIN_CLOSE_SOCK(s);
      return INVALID_SOCKET;
    }
    TLS_WIN_HOOK_ASYNC_SOERR(so_err);
    if (so_err != 0) {
      *last_wsa = so_err;
      TLS_WIN_CLOSE_SOCK(s);
      if (so_err == WSAEADDRINUSE && !retried_addrinuse) {
        retried_addrinuse = 1;
        continue;
      }
      return INVALID_SOCKET;
    }
    nb = 0;
    if (ioctlsocket(s, FIONBIO, &nb) != 0) {
      *last_wsa = WSAGetLastError();
      TLS_WIN_CLOSE_SOCK(s);
      return INVALID_SOCKET;
    }
    return s;
  }
}

static SOCKET TLS_WIN_CONNECT_ADDRS_NAME(
    const struct addrinfo *res,
    int32_t connect_timeout_ms,
    ULONGLONG deadline,
    int *timed_out,
    int *last_wsa) {
  SOCKET sock = INVALID_SOCKET;
  for (const struct addrinfo *ai = res; ai != NULL; ai = ai->ai_next) {
    sock = TLS_WIN_CONNECT_ADDR_NAME(ai, connect_timeout_ms, deadline, timed_out, last_wsa);
    if (sock != INVALID_SOCKET || *timed_out) {
      break;
    }
  }
  return sock;
}

#endif /* PION_TLS_WIN_CONNECT_H */
