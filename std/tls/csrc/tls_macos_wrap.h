/* Network.framework client over a caller-owned TCP socket. Included after
 * the native client and relay implementation in tls_macos.c. */

/* pion_tls_wrap_fd[_ex]: Network.framework cannot take a socket, so a
 * relay thread pumps bytes between `fd` and a one-shot loopback listener the
 * nw_connection connects to. `timeout_ms` bounds the relay accept plus the
 * handshake. */
static void *macos_wrap_fd(
    int32_t fd,
    const char *host,
    int32_t display_port,
    int32_t verify_cert,
    int32_t timeout_ms,
    const char *alpn_csv,
    const MacCancel *cancel,
    char *err_buf,
    int32_t err_cap) {
  /* Fail closed: verification needs the name to verify the peer against;
   * without one the trust evaluation would have no host to match. (Pion
   * checks first; this holds whoever the caller.) */
  if (verify_cert && !(host && host[0])) {
    set_err(err_buf, err_cap, "empty host name: verifying the peer needs the name it should have");
    return NULL;
  }
  if (cancel && cancel->pending(cancel->token)) {
    set_err(err_buf, err_cap, "TLS handshake cancelled");
    return NULL;
  }
  pthread_once(&g_sigpipe_once, ignore_sigpipe);
  if (fd < 0) {
    set_err(err_buf, err_cap, "TLS handshake with %s failed: invalid fd %d", host ? host : "", (int)fd);
    return NULL;
  }
  int lfd = socket(AF_INET, SOCK_STREAM, 0);
  if (lfd < 0) {
    set_err(err_buf, err_cap, "TLS handshake with %s failed: socket: %s", host ? host : "", strerror(errno));
    return NULL;
  }
  struct sockaddr_in addr;
  memset(&addr, 0, sizeof(addr));
  addr.sin_family = AF_INET;
  addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  addr.sin_port = 0;
  if (bind(lfd, (struct sockaddr *)&addr, sizeof(addr)) != 0 || listen(lfd, 1) != 0) {
    int e = errno;
    close(lfd);
    set_err(err_buf, err_cap, "TLS handshake with %s failed: local relay bind: %s", host ? host : "", strerror(e));
    return NULL;
  }
  socklen_t alen = sizeof(addr);
  if (getsockname(lfd, (struct sockaddr *)&addr, &alen) != 0) {
    int e = errno;
    close(lfd);
    set_err(err_buf, err_cap, "TLS handshake with %s failed: getsockname: %s", host ? host : "", strerror(e));
    return NULL;
  }
  int32_t local_port = (int32_t)ntohs(addr.sin_port);

  int wpipe[2];
  if (pipe(wpipe) != 0) {
    int e = errno;
    close(lfd);
    set_err(err_buf, err_cap, "TLS handshake with %s failed: pipe: %s", host ? host : "", strerror(e));
    return NULL;
  }

  FdRelay *relay = (FdRelay *)calloc(1, sizeof(FdRelay));
  if (!relay) {
    close(lfd);
    close(wpipe[0]);
    close(wpipe[1]);
    set_err(err_buf, err_cap, "out of memory");
    return NULL;
  }
  int me = pthread_mutex_init(&relay->shut_mu, NULL);
  if (me != 0) {
    close(lfd); close(wpipe[0]); close(wpipe[1]); free(relay);
    set_err(err_buf, err_cap, "TLS handshake with %s failed: mutex: %s", host ? host : "", strerror(me));
    return NULL;
  }
  relay->listen_fd = lfd;
  relay->user_fd = (int)fd;
  relay->wake_r = wpipe[0];
  relay->wake_w = wpipe[1];
  int wfl0 = fcntl(wpipe[0], F_GETFL), wfl1 = fcntl(wpipe[1], F_GETFL);
  if (wfl0 < 0 || fcntl(wpipe[0], F_SETFL, wfl0 | O_NONBLOCK) != 0 ||
      wfl1 < 0 || fcntl(wpipe[1], F_SETFL, wfl1 | O_NONBLOCK) != 0) {
    int e = errno;
    pthread_mutex_destroy(&relay->shut_mu);
    close(lfd); close(wpipe[0]); close(wpipe[1]); free(relay);
    set_err(err_buf, err_cap, "TLS handshake with %s failed: fcntl: %s", host ? host : "", strerror(e));
    return NULL;
  }
  __atomic_store_n(&relay->stop_at, 0, __ATOMIC_RELEASE);
  relay->user_fl = fcntl((int)fd, F_GETFL);
  if (relay->user_fl < 0 || fcntl((int)fd, F_SETFL, relay->user_fl | O_NONBLOCK) != 0) {
    int e = errno;
    pthread_mutex_destroy(&relay->shut_mu);
    close(lfd); close(wpipe[0]); close(wpipe[1]); free(relay);
    set_err(err_buf, err_cap, "TLS handshake with %s failed: fcntl: %s", host ? host : "", strerror(e));
    return NULL;
  }

  if (pthread_create(&relay->thread, NULL, relay_thread_main, relay) != 0) {
    int e = errno;
    fcntl((int)fd, F_SETFL, relay->user_fl);
    pthread_mutex_destroy(&relay->shut_mu);
    close(lfd); close(wpipe[0]); close(wpipe[1]); free(relay);
    set_err(err_buf, err_cap, "TLS handshake with %s failed: pthread_create: %s", host ? host : "", strerror(e));
    return NULL;
  }
  relay->started = 1;

  PionMacConn *c = macos_client_connect_endpoint(
      "127.0.0.1", local_port, host ? host : "", display_port, verify_cert, timeout_ms, alpn_csv, relay, cancel, err_buf, err_cap);
  if (!c) {
    /* Handshake failed: tear down local relay, do NOT close user_fd! */
    relay_stop_at(relay, 1);
    pthread_join(relay->thread, NULL);
    /* The socket goes back as it came: blocking mode included. */
    fcntl((int)fd, F_SETFL, relay->user_fl);
    if (relay->listen_fd >= 0) close(relay->listen_fd);
    close(relay->wake_r); close(relay->wake_w); pthread_mutex_destroy(&relay->shut_mu); free(relay);
    return NULL;
  }

#ifdef PION_TLS_TEST
  pthread_mutex_lock(&g_diag_mu);
  int hold = g_diag_hold_before_est;
  g_diag_hold_before_est = 0;
  pthread_mutex_unlock(&g_diag_mu);
  if (hold) {
    int32_t wr = diag_wait_relay_eof(10000, 1);
    pthread_mutex_lock(&relay->shut_mu); int hr = relay->hs_ready; pthread_mutex_unlock(&relay->shut_mu);
    int est = __atomic_load_n(&relay->established, __ATOMIC_ACQUIRE);
    pthread_mutex_lock(&g_diag_mu);
    g_diag_ready_eof_ok = (wr == 0 && hr == 1 && est == 0 && g_diag_shut_pending == 1 && g_diag_shut_done == 0 && g_diag_ready_checked == 1);
    pthread_mutex_unlock(&g_diag_mu);
  }
#endif
  pthread_mutex_lock(&c->mu);
  c->has_relay = 1;
  c->owns_user_fd = 1;
  c->relay = relay;
  pthread_mutex_unlock(&c->mu);
  __atomic_store_n(&relay->established, 1, __ATOMIC_RELEASE);
  return c;
}

void *pion_tls_wrap_fd(
    int32_t fd,
    const char *host,
    int32_t verify_cert,
    char *err_buf,
    int32_t err_cap) {
  if (!fw_ready(err_buf, err_cap)) {
    return NULL;
  }
  return macos_wrap_fd(fd, host, -1, verify_cert, 0, NULL, NULL, err_buf, err_cap);
}

void *pion_tls_wrap_fd_cancel(
    int32_t fd,
    const char *host,
    int32_t port,
    int32_t verify_cert,
    int32_t timeout_ms,
    const char *alpn_csv,
    char *err_buf,
    int32_t err_cap,
    int64_t token) {
  if (!fw_ready(err_buf, err_cap)) {
    return NULL;
  }
  const MacCancel cancel = {(void *)(intptr_t)token, tls_cancel_attach, pion_tls_cancel_finish, mac_cancel_io, tls_cancel_pending};
  return macos_wrap_fd(fd, host, port > 0 ? port : -1, verify_cert, timeout_ms, alpn_csv, &cancel, err_buf, err_cap);
}

void *pion_tls_wrap_fd_ex(
    int32_t fd, const char *host, int32_t port, int32_t verify_cert, int32_t timeout_ms,
    const char *alpn_csv, char *err_buf, int32_t err_cap) {
  if (!fw_ready(err_buf, err_cap)) return NULL;
  return macos_wrap_fd(fd, host, port > 0 ? port : -1, verify_cert, timeout_ms, alpn_csv, NULL, err_buf, err_cap);
}
