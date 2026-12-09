#define _POSIX_C_SOURCE 200809L

#include "tls_abi.h"
#include "tls_wake_reg.h"

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <openssl/err.h>
#include <openssl/ssl.h>
#include <openssl/x509v3.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <sys/types.h>
#ifdef __linux__
#include <sys/eventfd.h>
#endif
#include <time.h>
#include <unistd.h>

typedef struct {
  SSL *ssl;
  SSL_CTX *ctx;
  int fd;
  int wake_r;
  int wake_w;
  int wake_pending;
  int64_t wake_token;
  int owns_ctx;
  int owns_fd;
  int eof;
  int io_err;
  int32_t read_timeout_ms;
  int32_t write_timeout_ms;
} PionTlsConn;

typedef struct {
  SSL_CTX *ctx;
  int fd;
  int port;
  uint8_t *alpn_wire;
  size_t alpn_wire_len;
} PionTlsListener;

static pthread_once_t g_sigpipe_once = PTHREAD_ONCE_INIT;

static void ignore_sigpipe(void) {
  signal(SIGPIPE, SIG_IGN);
}

static void set_err(char *buf, int32_t cap, const char *fmt, ...) {
  if (!buf || cap <= 0) {
    return;
  }
  va_list ap;
  va_start(ap, fmt);
  vsnprintf(buf, (size_t)cap, fmt, ap);
  va_end(ap);
  buf[cap - 1] = '\0';
}

static int32_t copy_cstr(const char *src, char *buf, int32_t cap) {
  if (!buf || cap <= 0) {
    return 0;
  }
  if (!src) {
    buf[0] = '\0';
    return 0;
  }
  size_t len = strlen(src);
  if (len >= (size_t)cap) {
    len = (size_t)cap - 1;
  }
  memcpy(buf, src, len);
  buf[len] = '\0';
  return (int32_t)len;
}

static void drain_openssl_errors(char *out, size_t cap) {
  if (!out || cap == 0) {
    while (ERR_get_error() != 0) {
    }
    return;
  }
  out[0] = '\0';
  size_t pos = 0;
  unsigned long e;
  while ((e = ERR_get_error()) != 0) {
    char tmp[256];
    ERR_error_string_n(e, tmp, sizeof(tmp));
    size_t n = strlen(tmp);
    if (pos > 0 && pos + 2 < cap) {
      out[pos++] = ';';
      out[pos++] = ' ';
    }
    if (pos + n >= cap) {
      n = (cap - 1) - pos;
    }
    if (n > 0) {
      memcpy(out + pos, tmp, n);
      pos += n;
    }
    out[pos] = '\0';
  }
}

static int is_ip_literal(const char *host) {
  if (!host || !host[0]) {
    return 0;
  }
  struct in_addr a4;
  if (inet_pton(AF_INET, host, &a4) == 1) {
    return 1;
  }
  struct in6_addr a6;
  if (inet_pton(AF_INET6, host, &a6) == 1) {
    return 1;
  }
  return 0;
}

static int64_t now_ms(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (int64_t)ts.tv_sec * 1000LL + (int64_t)(ts.tv_nsec / 1000000L);
}

static int set_nonblocking(int fd, int on, int *saved_flags) {
  int fl = fcntl(fd, F_GETFL, 0);
  if (fl < 0) {
    return -1;
  }
  if (saved_flags) {
    *saved_flags = fl;
  }
  int next = on ? (fl | O_NONBLOCK) : (fl & ~O_NONBLOCK);
  if (next != fl && fcntl(fd, F_SETFL, next) < 0) {
    return -1;
  }
  return 0;
}

static int init_wake_fds(int *out_r, int *out_w) {
  *out_r = -1;
  *out_w = -1;
#ifdef __linux__
  int efd = eventfd(0, EFD_NONBLOCK | EFD_CLOEXEC);
  if (efd < 0) {
    return -1;
  }
  *out_r = efd;
  *out_w = efd;
  return 0;
#elif defined(__FreeBSD__) || defined(__OpenBSD__) || defined(__NetBSD__)
  int p[2];
  if (pipe2(p, O_CLOEXEC | O_NONBLOCK) != 0) {
    return -1;
  }
  *out_r = p[0];
  *out_w = p[1];
  return 0;
#else
  int p[2];
  if (pipe(p) != 0) {
    return -1;
  }
  for (int i = 0; i < 2; i++) {
    (void)fcntl(p[i], F_SETFD, FD_CLOEXEC);
    int fl = fcntl(p[i], F_GETFL, 0);
    if (fl < 0 || fcntl(p[i], F_SETFL, fl | O_NONBLOCK) < 0) {
      close(p[0]);
      close(p[1]);
      return -1;
    }
  }
  *out_r = p[0];
  *out_w = p[1];
  return 0;
#endif
}

static void close_wake_fds(int r, int w) {
  if (r >= 0) {
    close(r);
  }
  if (w >= 0 && w != r) {
    close(w);
  }
}

static int signal_wake_fd(int w) {
  if (w < 0) {
    return -1;
  }
#ifdef __linux__
  uint64_t one = 1;
  for (;;) {
    ssize_t n = write(w, &one, sizeof(one));
    if (n == (ssize_t)sizeof(one)) {
      return 0;
    }
    if (n < 0 && errno == EINTR) {
      continue;
    }
    if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
      return 0;
    }
    return -1;
  }
#else
  uint8_t b = 1;
  for (;;) {
    ssize_t n = write(w, &b, 1);
    if (n == 1) {
      return 0;
    }
    if (n < 0 && errno == EINTR) {
      continue;
    }
    if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
      return 0;
    }
    return -1;
  }
#endif
}

static void drain_wake_fd(int r) {
  if (r < 0) {
    return;
  }
#ifdef __linux__
  uint64_t val = 0;
  while (read(r, &val, sizeof(val)) < 0 && errno == EINTR) {
  }
#else
  uint8_t buf[64];
  for (;;) {
    ssize_t n = read(r, buf, sizeof(buf));
    if (n > 0) {
      continue;
    }
    if (n < 0 && errno == EINTR) {
      continue;
    }
    break;
  }
#endif
}

/* Returns > 0 if fd is ready, 0 on timeout, -3 if wake_r was signaled and a
 * pending wake flag was consumed, or -1 on poll error. */
static int wait_fd_deadline_wake(
    int fd, short events, int wake_r, int *wake_pending, int64_t deadline_ms) {
  for (;;) {
    int rem = -1;
    if (deadline_ms > 0) {
      int64_t diff = deadline_ms - now_ms();
      if (diff <= 0) {
        if (wake_r >= 0 && wake_pending &&
            __atomic_exchange_n(wake_pending, 0, __ATOMIC_SEQ_CST)) {
          drain_wake_fd(wake_r);
          return -3;
        }
        return 0;
      }
      rem = (diff > 2147483647LL) ? 2147483647 : (int)diff;
    }
    struct pollfd pfds[2];
    pfds[0].fd = fd;
    pfds[0].events = events;
    pfds[0].revents = 0;
    nfds_t nfds = 1;
    if (wake_r >= 0) {
      pfds[1].fd = wake_r;
      pfds[1].events = POLLIN;
      pfds[1].revents = 0;
      nfds = 2;
    }
    int pr = poll(pfds, nfds, rem);
    if (pr < 0) {
      if (errno == EINTR) {
        continue;
      }
      return -1;
    }
    if (pr > 0 && wake_r >= 0 && (pfds[1].revents & (POLLIN | POLLERR | POLLHUP))) {
      drain_wake_fd(wake_r);
      if (!wake_pending || __atomic_exchange_n(wake_pending, 0, __ATOMIC_SEQ_CST)) {
        return -3;
      }
      /* Stale wake fd byte from a wake already consumed at read entry. */
      if (pfds[0].revents != 0) {
        return 1;
      }
      continue;
    }
    return pr;
  }
}

static int wait_fd_deadline(int fd, short events, int64_t deadline_ms) {
  return wait_fd_deadline_wake(fd, events, -1, NULL, deadline_ms);
}

static int encode_alpn_wire(
    const char *csv,
    uint8_t **out_wire,
    size_t *out_len,
    char *err_buf,
    int32_t err_cap) {
  *out_wire = NULL;
  *out_len = 0;
  if (!csv || !csv[0]) {
    return 0;
  }
  size_t total = 0;
  const char *p = csv;
  while (*p) {
    const char *comma = strchr(p, ',');
    size_t len = comma ? (size_t)(comma - p) : strlen(p);
    if (len == 0 || len > 255) {
      set_err(err_buf, err_cap, "invalid ALPN protocol entry (must be 1..255 bytes)");
      return -1;
    }
    for (size_t i = 0; i < len; i++) {
      if ((unsigned char)p[i] > 0x7f) {
        set_err(err_buf, err_cap, "invalid ALPN protocol entry (must be ASCII)");
        return -1;
      }
    }
    total += 1 + len;
    if (total > 65535) {
      set_err(err_buf, err_cap, "invalid ALPN protocol list (total wire length exceeds 65535 bytes)");
      return -1;
    }
    if (!comma) {
      break;
    }
    p = comma + 1;
    if (!*p) {
      set_err(err_buf, err_cap, "invalid ALPN protocol list: trailing comma");
      return -1;
    }
  }
  uint8_t *buf = (uint8_t *)malloc(total);
  if (!buf) {
    set_err(err_buf, err_cap, "out of memory");
    return -1;
  }
  size_t pos = 0;
  p = csv;
  while (*p) {
    const char *comma = strchr(p, ',');
    size_t len = comma ? (size_t)(comma - p) : strlen(p);
    buf[pos++] = (uint8_t)len;
    memcpy(buf + pos, p, len);
    pos += len;
    if (!comma) {
      break;
    }
    p = comma + 1;
  }
  *out_wire = buf;
  *out_len = total;
  return 0;
}

static int server_alpn_select_cb(
    SSL *ssl,
    const unsigned char **out,
    unsigned char *outlen,
    const unsigned char *in,
    unsigned int inlen,
    void *arg) {
  (void)ssl;
  PionTlsListener *l = (PionTlsListener *)arg;
  if (!l || !l->alpn_wire || l->alpn_wire_len == 0) {
    return SSL_TLSEXT_ERR_NOACK;
  }
  unsigned char *selected = NULL;
  unsigned char selected_len = 0;
  if (SSL_select_next_proto(
          &selected,
          &selected_len,
          l->alpn_wire,
          (unsigned int)l->alpn_wire_len,
          in,
          inlen) == OPENSSL_NPN_NEGOTIATED) {
    *out = selected;
    *outlen = selected_len;
    return SSL_TLSEXT_ERR_OK;
  }
  return SSL_TLSEXT_ERR_NOACK;
}

const char *pion_tls_version(void) {
  return OpenSSL_version(OPENSSL_VERSION);
}

static void *openssl_client_handshake(
    int fd,
    const char *host,
    int32_t port,
    int32_t verify_cert,
    int64_t deadline_ms,
    const char *alpn_csv,
    char *err_buf,
    int32_t err_cap) {
  pthread_once(&g_sigpipe_once, ignore_sigpipe);
  drain_openssl_errors(NULL, 0);

  uint8_t *alpn_wire = NULL;
  size_t alpn_wire_len = 0;
  if (encode_alpn_wire(alpn_csv, &alpn_wire, &alpn_wire_len, err_buf, err_cap) != 0) {
    return NULL;
  }

  SSL_CTX *ctx = SSL_CTX_new(TLS_client_method());
  if (!ctx) {
    char errs[256];
    drain_openssl_errors(errs, sizeof(errs));
    free(alpn_wire);
    set_err(err_buf, err_cap, "SSL_CTX_new failed: %s", errs);
    return NULL;
  }
  SSL_CTX_set_min_proto_version(ctx, TLS1_2_VERSION);
  if (verify_cert) {
    if (SSL_CTX_set_default_verify_paths(ctx) != 1) {
      char errs[256];
      drain_openssl_errors(errs, sizeof(errs));
      free(alpn_wire);
      set_err(err_buf, err_cap, "loading the default CA store failed: %s", errs);
      SSL_CTX_free(ctx);
      return NULL;
    }
    SSL_CTX_set_verify(ctx, SSL_VERIFY_PEER, NULL);
  } else {
    SSL_CTX_set_verify(ctx, SSL_VERIFY_NONE, NULL);
  }

  SSL *ssl = SSL_new(ctx);
  if (!ssl) {
    char errs[256];
    drain_openssl_errors(errs, sizeof(errs));
    free(alpn_wire);
    set_err(err_buf, err_cap, "SSL_new failed: %s", errs);
    SSL_CTX_free(ctx);
    return NULL;
  }

  int ip = is_ip_literal(host);
  int ok = (SSL_set_fd(ssl, fd) == 1);
  if (ok && !ip && host && host[0]) {
    ok = (SSL_set_tlsext_host_name(ssl, host) == 1);
  }
  if (ok && verify_cert && host && host[0]) {
    if (ip) {
      ok = (X509_VERIFY_PARAM_set1_ip_asc(SSL_get0_param(ssl), host) == 1);
    } else {
      ok = (SSL_set1_host(ssl, host) == 1);
    }
  }
  if (ok && alpn_wire && alpn_wire_len > 0) {
    /* SSL_set_alpn_protos returns 0 on success (non-standard OpenSSL convention). */
    ok = (SSL_set_alpn_protos(ssl, alpn_wire, (unsigned int)alpn_wire_len) == 0);
  }
  free(alpn_wire);
  if (!ok) {
    char errs[256];
    drain_openssl_errors(errs, sizeof(errs));
    set_err(err_buf, err_cap, "TLS session setup for %s failed: %s", host ? host : "", errs);
    SSL_free(ssl);
    SSL_CTX_free(ctx);
    return NULL;
  }

  int saved_fl = -1;
  if (set_nonblocking(fd, 1, &saved_fl) != 0) {
    set_err(err_buf, err_cap, "TLS session setup for %s failed: %s", host ? host : "", strerror(errno));
    SSL_free(ssl);
    SSL_CTX_free(ctx);
    return NULL;
  }

  int rc = 0;
  int hs_timed_out = 0;
  int hs_poll_err = 0;
  if (deadline_ms > 0 && now_ms() >= deadline_ms) {
    hs_timed_out = 1;
  } else {
    for (;;) {
      errno = 0;
      rc = SSL_connect(ssl);
      if (rc == 1) {
        if (deadline_ms > 0 && now_ms() >= deadline_ms) {
          hs_timed_out = 1;
          rc = 0;
        }
        break;
      }
      int ssl_err = SSL_get_error(ssl, rc);
      if (ssl_err == SSL_ERROR_WANT_READ || ssl_err == SSL_ERROR_WANT_WRITE) {
        int pr = wait_fd_deadline(
            fd, ssl_err == SSL_ERROR_WANT_WRITE ? POLLOUT : POLLIN, deadline_ms);
        if (pr == 0) {
          hs_timed_out = 1;
          break;
        }
        if (pr < 0) {
          hs_poll_err = errno;
          break;
        }
        continue;
      }
      break;
    }
  }
  if (rc != 1) {
    int ssl_err = SSL_get_error(ssl, rc);
    long vr = SSL_get_verify_result(ssl);
    char errs[256];
    drain_openssl_errors(errs, sizeof(errs));
    if (saved_fl >= 0) {
      (void)fcntl(fd, F_SETFL, saved_fl);
    }
    if (hs_timed_out) {
      if (port >= 0) {
        set_err(err_buf, err_cap, "TLS handshake with %s:%d timed out", host ? host : "", (int)port);
      } else {
        set_err(err_buf, err_cap, "TLS handshake with %s timed out", host ? host : "");
      }
      SSL_free(ssl);
      SSL_CTX_free(ctx);
      return NULL;
    }
    if (hs_poll_err != 0) {
      set_err(err_buf, err_cap, "TLS handshake poll failed: %s", strerror(hs_poll_err));
      SSL_free(ssl);
      SSL_CTX_free(ctx);
      return NULL;
    }
    if (port >= 0) {
      if (verify_cert && vr != X509_V_OK) {
        set_err(
            err_buf,
            err_cap,
            "TLS handshake with %s:%d failed (rc=%d, ssl_error=%d)%s%s (certificate verify error %ld: %s)",
            host ? host : "",
            (int)port,
            rc,
            ssl_err,
            errs[0] ? ": " : "",
            errs,
            vr,
            X509_verify_cert_error_string(vr));
      } else {
        set_err(
            err_buf,
            err_cap,
            "TLS handshake with %s:%d failed (rc=%d, ssl_error=%d)%s%s",
            host ? host : "",
            (int)port,
            rc,
            ssl_err,
            errs[0] ? ": " : "",
            errs);
      }
    } else {
      if (verify_cert && vr != X509_V_OK) {
        set_err(
            err_buf,
            err_cap,
            "TLS handshake with %s failed (rc=%d, ssl_error=%d)%s%s (certificate verify error %ld: %s)",
            host ? host : "",
            rc,
            ssl_err,
            errs[0] ? ": " : "",
            errs,
            vr,
            X509_verify_cert_error_string(vr));
      } else {
        set_err(
            err_buf,
            err_cap,
            "TLS handshake with %s failed (rc=%d, ssl_error=%d)%s%s",
            host ? host : "",
            rc,
            ssl_err,
            errs[0] ? ": " : "",
            errs);
      }
    }
    SSL_free(ssl);
    SSL_CTX_free(ctx);
    return NULL;
  }

  PionTlsConn *c = (PionTlsConn *)calloc(1, sizeof(PionTlsConn));
  if (!c) {
    if (saved_fl >= 0) {
      (void)fcntl(fd, F_SETFL, saved_fl);
    }
    SSL_free(ssl);
    SSL_CTX_free(ctx);
    set_err(err_buf, err_cap, "out of memory");
    return NULL;
  }
  c->wake_r = -1;
  c->wake_w = -1;
  if (init_wake_fds(&c->wake_r, &c->wake_w) != 0) {
    if (saved_fl >= 0) {
      (void)fcntl(fd, F_SETFL, saved_fl);
    }
    free(c);
    SSL_free(ssl);
    SSL_CTX_free(ctx);
    set_err(err_buf, err_cap, "TLS wake setup failed: %s", strerror(errno));
    return NULL;
  }
  c->ssl = ssl;
  c->ctx = ctx;
  c->fd = fd;
  c->owns_ctx = 1;
  c->owns_fd = 1;
  c->wake_token = pion_tls_wake_reg_add(c);
  if (c->wake_token == 0) {
    if (saved_fl >= 0) {
      (void)fcntl(fd, F_SETFL, saved_fl);
    }
    close_wake_fds(c->wake_r, c->wake_w);
    free(c);
    SSL_free(ssl);
    SSL_CTX_free(ctx);
    set_err(err_buf, err_cap, "out of memory");
    return NULL;
  }
  return c;
}

void *pion_tls_connect_ex(
    const char *host,
    int32_t port,
    int32_t verify_cert,
    int32_t connect_timeout_ms,
    const char *alpn_csv,
    int32_t *out_fd,
    char *err_buf,
    int32_t err_cap) {
  pthread_once(&g_sigpipe_once, ignore_sigpipe);
  if (out_fd) {
    *out_fd = -1;
  }
  if (!host || !host[0] || port < 1 || port > 65535) {
    set_err(err_buf, err_cap, "connect to %s:%d failed: invalid host or port", host ? host : "", (int)port);
    return NULL;
  }
  if (alpn_csv && alpn_csv[0]) {
    uint8_t *probe_wire = NULL;
    size_t probe_len = 0;
    if (encode_alpn_wire(alpn_csv, &probe_wire, &probe_len, err_buf, err_cap) != 0) {
      return NULL;
    }
    free(probe_wire);
  }

  char port_str[16];
  snprintf(port_str, sizeof(port_str), "%d", (int)port);

  struct addrinfo hints;
  memset(&hints, 0, sizeof(hints));
  hints.ai_family = AF_UNSPEC;
  hints.ai_socktype = SOCK_STREAM;

  struct addrinfo *res = NULL;
  int gai = getaddrinfo(host, port_str, &hints, &res);
  if (gai != 0 || !res) {
    set_err(err_buf, err_cap, "connect to %s:%d failed: %s", host, (int)port, gai_strerror(gai));
    return NULL;
  }

  int64_t deadline = connect_timeout_ms > 0 ? now_ms() + connect_timeout_ms : 0;
  int fd = -1;
  int last_errno = 0;
  int timed_out = 0;
  for (struct addrinfo *ai = res; ai != NULL; ai = ai->ai_next) {
    int s = socket(ai->ai_family, ai->ai_socktype, ai->ai_protocol);
    if (s < 0) {
      last_errno = errno;
      continue;
    }
    if (connect_timeout_ms <= 0) {
      if (connect(s, ai->ai_addr, ai->ai_addrlen) == 0) {
        fd = s;
        break;
      }
      last_errno = errno;
      close(s);
    } else {
      int64_t rem = deadline - now_ms();
      if (rem <= 0) {
        close(s);
        timed_out = 1;
        break;
      }
      int fl = fcntl(s, F_GETFL, 0);
      if (fl < 0 || fcntl(s, F_SETFL, fl | O_NONBLOCK) < 0) {
        last_errno = errno;
        close(s);
        continue;
      }
      int cr = connect(s, ai->ai_addr, ai->ai_addrlen);
      if (cr == 0) {
        (void)fcntl(s, F_SETFL, fl);
        fd = s;
        break;
      }
      if (errno != EINPROGRESS) {
        last_errno = errno;
        close(s);
        continue;
      }
      int pr = wait_fd_deadline(s, POLLOUT, deadline);
      if (pr == 0) {
        close(s);
        timed_out = 1;
        break;
      }
      if (pr < 0) {
        last_errno = errno;
        close(s);
        continue;
      }
      int so_err = 0;
      socklen_t slen = sizeof(so_err);
      if (getsockopt(s, SOL_SOCKET, SO_ERROR, &so_err, &slen) != 0 || so_err != 0) {
        last_errno = so_err ? so_err : errno;
        close(s);
        continue;
      }
      (void)fcntl(s, F_SETFL, fl);
      fd = s;
      break;
    }
  }
  freeaddrinfo(res);

  if (fd < 0) {
    if (timed_out) {
      set_err(err_buf, err_cap, "connect to %s:%d timed out", host, (int)port);
    } else {
      set_err(err_buf, err_cap, "connect to %s:%d failed: %s", host, (int)port, strerror(last_errno));
    }
    return NULL;
  }

  if (deadline > 0 && now_ms() >= deadline) {
    close(fd);
    set_err(err_buf, err_cap, "TLS handshake with %s:%d timed out", host, (int)port);
    return NULL;
  }

  void *h = openssl_client_handshake(fd, host, port, verify_cert, deadline, alpn_csv, err_buf, err_cap);
  if (!h) {
    close(fd);
    return NULL;
  }
  if (out_fd) {
    *out_fd = fd;
  }
  return h;
}

void *pion_tls_connect(
    const char *host,
    int32_t port,
    int32_t verify_cert,
    int32_t *out_fd,
    char *err_buf,
    int32_t err_cap) {
  return pion_tls_connect_ex(host, port, verify_cert, 0, NULL, out_fd, err_buf, err_cap);
}

void *pion_tls_wrap_fd(
    int32_t fd,
    const char *host,
    int32_t verify_cert,
    char *err_buf,
    int32_t err_cap) {
  if (fd < 0) {
    set_err(err_buf, err_cap, "TLS handshake with %s failed: invalid fd %d", host ? host : "", (int)fd);
    return NULL;
  }
  return openssl_client_handshake((int)fd, host ? host : "", -1, verify_cert, 0, NULL, err_buf, err_cap);
}

int32_t pion_tls_protocol(void *h, char *buf, int32_t cap) {
  if (!h) {
    return copy_cstr("", buf, cap);
  }
  PionTlsConn *c = (PionTlsConn *)h;
  return copy_cstr(SSL_get_version(c->ssl), buf, cap);
}

int32_t pion_tls_cipher(void *h, char *buf, int32_t cap) {
  if (!h) {
    return copy_cstr("", buf, cap);
  }
  PionTlsConn *c = (PionTlsConn *)h;
  const SSL_CIPHER *cipher = SSL_get_current_cipher(c->ssl);
  if (!cipher) {
    return copy_cstr("", buf, cap);
  }
  return copy_cstr(SSL_CIPHER_get_name(cipher), buf, cap);
}

int32_t pion_tls_peer_sni(void *h, char *buf, int32_t cap) {
  if (!h) {
    return copy_cstr("", buf, cap);
  }
  PionTlsConn *c = (PionTlsConn *)h;
  const char *sni = SSL_get_servername(c->ssl, TLSEXT_NAMETYPE_host_name);
  return copy_cstr(sni ? sni : "", buf, cap);
}

int32_t pion_tls_alpn(void *h, char *buf, int32_t cap) {
  if (!h || !buf || cap <= 0) {
    return copy_cstr("", buf, cap);
  }
  PionTlsConn *c = (PionTlsConn *)h;
  const unsigned char *proto = NULL;
  unsigned int len = 0;
  SSL_get0_alpn_selected(c->ssl, &proto, &len);
  if (!proto || len == 0) {
    buf[0] = '\0';
    return 0;
  }
  size_t take = (size_t)len;
  if (take >= (size_t)cap) {
    take = (size_t)cap - 1;
  }
  memcpy(buf, proto, take);
  buf[take] = '\0';
  return (int32_t)take;
}

int32_t pion_tls_set_timeout(void *h, int32_t read_timeout_ms, int32_t write_timeout_ms) {
  if (!h) {
    return -1;
  }
  PionTlsConn *c = (PionTlsConn *)h;
  c->read_timeout_ms = read_timeout_ms > 0 ? read_timeout_ms : 0;
  c->write_timeout_ms = write_timeout_ms > 0 ? write_timeout_ms : 0;
  return 0;
}

int32_t pion_tls_write_ex(
    void *h,
    const uint8_t *data,
    int32_t len,
    int32_t timeout_ms,
    char *err_buf,
    int32_t err_cap) {
  if (!h) {
    set_err(err_buf, err_cap, "TLS write on closed connection");
    return -1;
  }
  if (len <= 0) {
    return 0;
  }
  pthread_once(&g_sigpipe_once, ignore_sigpipe);
  PionTlsConn *c = (PionTlsConn *)h;
  int32_t eff = (timeout_ms > 0) ? timeout_ms : ((timeout_ms == 0) ? c->write_timeout_ms : 0);
  int64_t deadline = eff > 0 ? now_ms() + eff : 0;
  int32_t total = 0;
  while (total < len) {
    errno = 0;
    int rc = SSL_write(c->ssl, data + total, (int)(len - total));
    if (rc > 0) {
      total += rc;
      continue;
    }
    int saved_errno = errno;
    int ssl_err = SSL_get_error(c->ssl, rc);
    if (ssl_err == SSL_ERROR_WANT_READ || ssl_err == SSL_ERROR_WANT_WRITE) {
      int pr = wait_fd_deadline(
          c->fd, ssl_err == SSL_ERROR_WANT_WRITE ? POLLOUT : POLLIN, deadline);
      if (pr == 0) {
        set_err(err_buf, err_cap, "TLS write timed out");
        return -1;
      }
      if (pr < 0) {
        set_err(err_buf, err_cap, "TLS write poll failed: %s", strerror(errno));
        return -1;
      }
      continue;
    }
    char errs[256];
    drain_openssl_errors(errs, sizeof(errs));
    if (errs[0]) {
      set_err(
          err_buf,
          err_cap,
          "SSL_write failed (rc=%d, ssl_error=%d): %s",
          rc,
          ssl_err,
          errs);
    } else if (saved_errno != 0) {
      set_err(err_buf, err_cap, "SSL_write failed: %s", strerror(saved_errno));
    } else {
      set_err(err_buf, err_cap, "SSL_write failed (rc=%d, ssl_error=%d)", rc, ssl_err);
    }
    return -1;
  }
  return total;
}

int32_t pion_tls_write(
    void *h,
    const uint8_t *data,
    int32_t len,
    char *err_buf,
    int32_t err_cap) {
  return pion_tls_write_ex(h, data, len, 0, err_buf, err_cap);
}

int32_t pion_tls_read_ex(
    void *h,
    uint8_t *buf,
    int32_t max_bytes,
    int32_t timeout_ms,
    char *err_buf,
    int32_t err_cap) {
  if (err_buf && err_cap > 0) {
    err_buf[0] = '\0';
  }
  if (!h) {
    set_err(err_buf, err_cap, "TLS read on closed connection");
    return -1;
  }
  if (!buf || max_bytes <= 0) {
    return 0;
  }
  PionTlsConn *c = (PionTlsConn *)h;
  if (c->io_err) {
    set_err(err_buf, err_cap, "TLS read: previous transport error");
    return -1;
  }
  if (c->eof) {
    return 0;
  }
  if (__atomic_exchange_n(&c->wake_pending, 0, __ATOMIC_SEQ_CST)) {
    drain_wake_fd(c->wake_r);
    return -3;
  }
  int32_t eff = (timeout_ms > 0) ? timeout_ms : ((timeout_ms == 0) ? c->read_timeout_ms : 0);
  int64_t deadline = eff > 0 ? now_ms() + eff : 0;

  for (;;) {
    errno = 0;
    int n = SSL_read(c->ssl, buf, (int)max_bytes);
    int saved_errno = errno;
    if (n > 0) {
      return (int32_t)n;
    }
    int ssl_err = SSL_get_error(c->ssl, n);
    if (ssl_err == SSL_ERROR_ZERO_RETURN) {
      c->eof = 1;
      return 0;
    }
    if (ssl_err == SSL_ERROR_WANT_READ || ssl_err == SSL_ERROR_WANT_WRITE) {
      int pr = wait_fd_deadline_wake(
          c->fd,
          ssl_err == SSL_ERROR_WANT_WRITE ? POLLOUT : POLLIN,
          c->wake_r,
          &c->wake_pending,
          deadline);
      if (pr == -3) {
        return -3;
      }
      if (pr == 0) {
        return -2;
      }
      if (pr < 0) {
        c->io_err = 1;
        set_err(err_buf, err_cap, "TLS read poll failed: %s", strerror(errno));
        return -1;
      }
      continue;
    }
    char errs[256];
    drain_openssl_errors(errs, sizeof(errs));
    if (n == 0 && ssl_err == SSL_ERROR_SYSCALL && saved_errno == 0 && !errs[0]) {
      c->eof = 1;
      return 0;
    }
    c->io_err = 1;
    if (errs[0]) {
      set_err(err_buf, err_cap, "SSL_read failed (rc=%d, ssl_error=%d): %s", n, ssl_err, errs);
    } else if (saved_errno != 0) {
      set_err(err_buf, err_cap, "SSL_read failed: %s", strerror(saved_errno));
    } else {
      set_err(err_buf, err_cap, "SSL_read failed (rc=%d, ssl_error=%d)", n, ssl_err);
    }
    return -1;
  }
}

int32_t pion_tls_read(void *h, uint8_t *buf, int32_t max_bytes) {
  int32_t n = pion_tls_read_ex(h, buf, max_bytes, 0, NULL, 0);
  return (n == -2 || n == -3) ? -1 : n;
}

int32_t pion_tls_wake(void *h) {
  if (!h) {
    return -1;
  }
  PionTlsConn *c = (PionTlsConn *)h;
  __atomic_store_n(&c->wake_pending, 1, __ATOMIC_SEQ_CST);
  return signal_wake_fd(c->wake_w);
}

int64_t pion_tls_wake_token_of(void *h) {
  return h ? ((PionTlsConn *)h)->wake_token : 0;
}

int32_t pion_tls_wake_token(int64_t token) {
  return pion_tls_wake_reg_signal(token);
}

void pion_tls_close(void *h) {
  if (!h) {
    return;
  }
  PionTlsConn *c = (PionTlsConn *)h;
  pion_tls_wake_reg_remove(c->wake_token);
  c->wake_token = 0;
  if (c->ssl) {
    SSL_shutdown(c->ssl);
    SSL_free(c->ssl);
  }
  if (c->owns_ctx && c->ctx) {
    SSL_CTX_free(c->ctx);
  }
  drain_openssl_errors(NULL, 0);
  close_wake_fds(c->wake_r, c->wake_w);
  c->wake_r = -1;
  c->wake_w = -1;
  if (c->owns_fd && c->fd >= 0) {
    close(c->fd);
  }
  free(c);
}

void *pion_tls_listen_ex(
    const char *host,
    int32_t port,
    const char *cert_pem,
    const char *key_pem,
    const char *alpn_csv,
    int32_t *out_fd,
    int32_t *out_port,
    char *err_buf,
    int32_t err_cap) {
  pthread_once(&g_sigpipe_once, ignore_sigpipe);
  if (out_fd) {
    *out_fd = -1;
  }
  if (out_port) {
    *out_port = 0;
  }
  drain_openssl_errors(NULL, 0);

  uint8_t *alpn_wire = NULL;
  size_t alpn_wire_len = 0;
  if (encode_alpn_wire(alpn_csv, &alpn_wire, &alpn_wire_len, err_buf, err_cap) != 0) {
    return NULL;
  }

  SSL_CTX *ctx = SSL_CTX_new(TLS_server_method());
  if (!ctx) {
    char errs[256];
    drain_openssl_errors(errs, sizeof(errs));
    free(alpn_wire);
    set_err(err_buf, err_cap, "SSL_CTX_new failed: %s", errs);
    return NULL;
  }
  SSL_CTX_set_min_proto_version(ctx, TLS1_2_VERSION);

  if (SSL_CTX_use_certificate_chain_file(ctx, cert_pem) != 1) {
    char errs[256];
    drain_openssl_errors(errs, sizeof(errs));
    free(alpn_wire);
    set_err(err_buf, err_cap, "loading certificate chain `%s` failed: %s", cert_pem, errs);
    SSL_CTX_free(ctx);
    return NULL;
  }
  if (SSL_CTX_use_PrivateKey_file(ctx, key_pem, SSL_FILETYPE_PEM) != 1) {
    char errs[256];
    drain_openssl_errors(errs, sizeof(errs));
    free(alpn_wire);
    set_err(err_buf, err_cap, "loading private key `%s` failed: %s", key_pem, errs);
    SSL_CTX_free(ctx);
    return NULL;
  }
  if (SSL_CTX_check_private_key(ctx) != 1) {
    char errs[256];
    drain_openssl_errors(errs, sizeof(errs));
    free(alpn_wire);
    set_err(
        err_buf,
        err_cap,
        "private key `%s` does not match certificate `%s`: %s",
        key_pem,
        cert_pem,
        errs);
    SSL_CTX_free(ctx);
    return NULL;
  }

  int fd = socket(AF_INET, SOCK_STREAM, 0);
  if (fd < 0) {
    free(alpn_wire);
    set_err(err_buf, err_cap, "listen on %s:%d failed: %s", host ? host : "", (int)port, strerror(errno));
    SSL_CTX_free(ctx);
    return NULL;
  }
  int yes = 1;
  setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));

  struct sockaddr_in addr;
  memset(&addr, 0, sizeof(addr));
  addr.sin_family = AF_INET;
  addr.sin_port = htons((uint16_t)port);
  if (!host || !host[0]) {
    addr.sin_addr.s_addr = htonl(INADDR_ANY);
  } else if (strcmp(host, "localhost") == 0) {
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  } else if (inet_pton(AF_INET, host, &addr.sin_addr) != 1) {
    close(fd);
    free(alpn_wire);
    SSL_CTX_free(ctx);
    set_err(err_buf, err_cap, "listen on %s:%d failed: invalid bind address", host, (int)port);
    return NULL;
  }

  if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0 || listen(fd, 128) != 0) {
    int e = errno;
    close(fd);
    free(alpn_wire);
    SSL_CTX_free(ctx);
    set_err(err_buf, err_cap, "listen on %s:%d failed: %s", host ? host : "", (int)port, strerror(e));
    return NULL;
  }

  struct sockaddr_in bound;
  socklen_t blen = sizeof(bound);
  int bound_port = (int)port;
  if (getsockname(fd, (struct sockaddr *)&bound, &blen) == 0) {
    bound_port = (int)ntohs(bound.sin_port);
  }

  PionTlsListener *l = (PionTlsListener *)calloc(1, sizeof(PionTlsListener));
  if (!l) {
    close(fd);
    free(alpn_wire);
    SSL_CTX_free(ctx);
    set_err(err_buf, err_cap, "out of memory");
    return NULL;
  }
  l->ctx = ctx;
  l->fd = fd;
  l->port = bound_port;
  l->alpn_wire = alpn_wire;
  l->alpn_wire_len = alpn_wire_len;
  if (l->alpn_wire && l->alpn_wire_len > 0) {
    SSL_CTX_set_alpn_select_cb(ctx, server_alpn_select_cb, l);
  }
  if (out_fd) {
    *out_fd = fd;
  }
  if (out_port) {
    *out_port = bound_port;
  }
  return l;
}

void *pion_tls_listen(
    const char *host,
    int32_t port,
    const char *cert_pem,
    const char *key_pem,
    int32_t *out_fd,
    int32_t *out_port,
    char *err_buf,
    int32_t err_cap) {
  return pion_tls_listen_ex(host, port, cert_pem, key_pem, NULL, out_fd, out_port, err_buf, err_cap);
}

void *pion_tls_accept(
    void *lh,
    int32_t *out_fd,
    char *sni_buf,
    int32_t sni_cap,
    char *err_buf,
    int32_t err_cap) {
  if (out_fd) {
    *out_fd = -1;
  }
  if (sni_buf && sni_cap > 0) {
    sni_buf[0] = '\0';
  }
  if (!lh) {
    set_err(err_buf, err_cap, "accept on closed listener");
    return NULL;
  }
  PionTlsListener *l = (PionTlsListener *)lh;
  int cfd = accept(l->fd, NULL, NULL);
  if (cfd < 0) {
    set_err(err_buf, err_cap, "accept on listener fd %d failed: %s", l->fd, strerror(errno));
    return NULL;
  }

  drain_openssl_errors(NULL, 0);
  SSL *ssl = SSL_new(l->ctx);
  if (!ssl) {
    char errs[256];
    drain_openssl_errors(errs, sizeof(errs));
    close(cfd);
    set_err(err_buf, err_cap, "SSL_new failed: %s", errs);
    return NULL;
  }
  if (SSL_set_fd(ssl, cfd) != 1) {
    char errs[256];
    drain_openssl_errors(errs, sizeof(errs));
    SSL_free(ssl);
    close(cfd);
    set_err(err_buf, err_cap, "SSL_set_fd failed: %s", errs);
    return NULL;
  }
  if (set_nonblocking(cfd, 1, NULL) != 0) {
    SSL_free(ssl);
    close(cfd);
    set_err(err_buf, err_cap, "TLS server handshake failed: %s", strerror(errno));
    return NULL;
  }
  int rc = 0;
  for (;;) {
    errno = 0;
    rc = SSL_accept(ssl);
    if (rc == 1) {
      break;
    }
    int ssl_err = SSL_get_error(ssl, rc);
    if (ssl_err == SSL_ERROR_WANT_READ || ssl_err == SSL_ERROR_WANT_WRITE) {
      int pr = wait_fd_deadline(
          cfd, ssl_err == SSL_ERROR_WANT_WRITE ? POLLOUT : POLLIN, 0);
      if (pr < 0) {
        break;
      }
      continue;
    }
    break;
  }
  if (rc != 1) {
    int ssl_err = SSL_get_error(ssl, rc);
    char errs[256];
    drain_openssl_errors(errs, sizeof(errs));
    SSL_free(ssl);
    close(cfd);
    set_err(
        err_buf,
        err_cap,
        "TLS server handshake failed (rc=%d, ssl_error=%d)%s%s",
        rc,
        ssl_err,
        errs[0] ? ": " : "",
        errs);
    return NULL;
  }

  const char *sni = SSL_get_servername(ssl, TLSEXT_NAMETYPE_host_name);
  copy_cstr(sni ? sni : "", sni_buf, sni_cap);

  PionTlsConn *c = (PionTlsConn *)calloc(1, sizeof(PionTlsConn));
  if (!c) {
    SSL_free(ssl);
    close(cfd);
    set_err(err_buf, err_cap, "out of memory");
    return NULL;
  }
  c->wake_r = -1;
  c->wake_w = -1;
  if (init_wake_fds(&c->wake_r, &c->wake_w) != 0) {
    free(c);
    SSL_free(ssl);
    close(cfd);
    set_err(err_buf, err_cap, "TLS wake setup failed: %s", strerror(errno));
    return NULL;
  }
  c->ssl = ssl;
  c->ctx = l->ctx;
  c->fd = cfd;
  c->owns_ctx = 0;
  c->owns_fd = 1;
  c->wake_token = pion_tls_wake_reg_add(c);
  if (c->wake_token == 0) {
    close_wake_fds(c->wake_r, c->wake_w);
    free(c);
    SSL_free(ssl);
    close(cfd);
    set_err(err_buf, err_cap, "out of memory");
    return NULL;
  }
  if (out_fd) {
    *out_fd = cfd;
  }
  return c;
}

void pion_tls_listener_close(void *lh) {
  if (!lh) {
    return;
  }
  PionTlsListener *l = (PionTlsListener *)lh;
  if (l->ctx) {
    SSL_CTX_free(l->ctx);
  }
  drain_openssl_errors(NULL, 0);
  if (l->fd >= 0) {
    close(l->fd);
  }
  free(l->alpn_wire);
  free(l);
}

void pion_tls_android_set_vm(void *vm) {
  (void)vm;
}
