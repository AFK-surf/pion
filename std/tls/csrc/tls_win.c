#define SECURITY_WIN32
#define WIN32_LEAN_AND_MEAN

#include "tls_abi.h"

#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include "tls_wake_reg.h"
#include "pion_ioerr.h"
#ifndef SCHANNEL_USE_BLACKLISTS
#define SCHANNEL_USE_BLACKLISTS
#endif
#include <subauth.h>
#include <security.h>
#include <schannel.h>
#include <wincrypt.h>

#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifndef SP_PROT_TLS1_2_CLIENT
#define SP_PROT_TLS1_2_CLIENT 0x00000800
#endif
#ifndef SP_PROT_TLS1_3_CLIENT
#define SP_PROT_TLS1_3_CLIENT 0x00002000
#endif
#ifndef SP_PROT_SSL2_CLIENT
#define SP_PROT_SSL2_CLIENT 0x00000008
#endif
#ifndef SP_PROT_SSL3_CLIENT
#define SP_PROT_SSL3_CLIENT 0x00000020
#endif
#ifndef SP_PROT_TLS1_0_CLIENT
#define SP_PROT_TLS1_0_CLIENT 0x00000080
#endif
#ifndef SP_PROT_TLS1_1_CLIENT
#define SP_PROT_TLS1_1_CLIENT 0x00000200
#endif
#ifndef SCH_USE_STRONG_CRYPTO
#define SCH_USE_STRONG_CRYPTO 0x00400000
#endif

static INIT_ONCE g_wsa_once = INIT_ONCE_STATIC_INIT;

static BOOL CALLBACK init_wsa_cb(PINIT_ONCE once, PVOID param, PVOID *ctx) {
  (void)once;
  (void)param;
  (void)ctx;
  WSADATA wsa;
  WSAStartup(MAKEWORD(2, 2), &wsa);
  return TRUE;
}

static void ensure_wsa(void) {
  InitOnceExecuteOnce(&g_wsa_once, init_wsa_cb, NULL, NULL);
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

const char *pion_tls_version(void) {
  return "Windows Schannel (TLS 1.2/1.3)";
}

typedef struct {
  SOCKET sock;
  WSAEVENT sock_ev;
  WSAEVENT wake_ev;
  volatile LONG wake_pending;
  volatile LONG io_cancelled;
  int cancel_write;
  int64_t wake_token;
  CredHandle cred;
  CtxtHandle ctxt;
  SecPkgContext_StreamSizes sizes;
  int has_cred;
  int has_ctxt;
  int owns_sock;
  /* This handshake switched the caller's socket to non-blocking (undone on failure). */
  int nb_set;
  int eof;
  int io_err;
  int in_renegotiate;
  SECURITY_STATUS reneg_ss;
  int32_t last_io_kind;
  int32_t last_io_code;
  int32_t read_timeout_ms;
  int32_t write_timeout_ms;
  uint8_t *enc_buf;
  size_t enc_len;
  size_t enc_cap;
  uint8_t *dec_buf;
  size_t dec_off;
  size_t dec_len;
  size_t dec_cap;
  uint8_t *tx_buf;
  size_t tx_off;
  size_t tx_len;
  char protocol[32];
  char cipher[64];
  char alpn[256];
  WCHAR *target_w;
} PionWinConn;

static int win_set_nonblocking(SOCKET sock, int on) {
  u_long mode = on ? 1UL : 0UL;
  return ioctlsocket(sock, FIONBIO, &mode);
}

/* Returns > 0 if ready, 0 on timeout, < 0 on WSA error. */
static int win_wait_sock(SOCKET sock, int for_write, ULONGLONG deadline) {
  for (;;) {
    fd_set fds;
    fd_set efds;
    FD_ZERO(&fds);
    FD_ZERO(&efds);
    FD_SET(sock, &fds);
    FD_SET(sock, &efds);
    struct timeval tv;
    struct timeval *tvp = NULL;
    if (deadline > 0) {
      ULONGLONG now = GetTickCount64();
      if (now >= deadline) {
        return 0;
      }
      ULONGLONG rem = deadline - now;
      tv.tv_sec = (long)(rem / 1000ULL);
      tv.tv_usec = (long)((rem % 1000ULL) * 1000ULL);
      tvp = &tv;
    }
    int sr = select(0, for_write ? NULL : &fds, for_write ? &fds : NULL, &efds, tvp);
    if (sr == SOCKET_ERROR) {
      if (WSAGetLastError() == WSAEINTR) {
        continue;
      }
      return -1;
    }
    return sr;
  }
}

/* Returns > 0 if ready, 0 on timeout, -3 if woken (and wake_ev reset), < 0 on WSA error. */
static int win_wait_sock_ex(PionWinConn *c, int for_write, int allow_wake, ULONGLONG deadline) {
  if (!allow_wake || !c || c->sock_ev == WSA_INVALID_EVENT || c->wake_ev == WSA_INVALID_EVENT) {
    return win_wait_sock(c->sock, for_write, deadline);
  }
  for (;;) {
    if (InterlockedCompareExchange(&c->io_cancelled, 0, 0)) return -3;
    if (allow_wake == 1 && InterlockedExchange(&c->wake_pending, 0) != 0) {
      WSAResetEvent(c->wake_ev);
      return -3;
    }
    DWORD wait_ms = WSA_INFINITE;
    if (deadline > 0) {
      ULONGLONG now = GetTickCount64();
      if (now >= deadline) {
        return 0;
      }
      ULONGLONG rem = deadline - now;
      wait_ms = (rem > 0x7FFFFFFFULL) ? 0x7FFFFFFFU : (DWORD)rem;
    }
    WSAEVENT evs[2];
    evs[0] = c->wake_ev;
    evs[1] = c->sock_ev;
    DWORD wr = WSAWaitForMultipleEvents(2, evs, FALSE, wait_ms, FALSE);
    if (wr == WSA_WAIT_EVENT_0) {
      WSAResetEvent(c->wake_ev);
      if (InterlockedCompareExchange(&c->io_cancelled, 0, 0)) return -3;
      if (allow_wake == 1 && InterlockedExchange(&c->wake_pending, 0) != 0) {
        return -3;
      }
      /* Stale event from a wake already consumed at read entry. */
      continue;
    }
    if (wr == WSA_WAIT_EVENT_0 + 1) {
      WSANETWORKEVENTS ne;
      memset(&ne, 0, sizeof(ne));
      if (WSAEnumNetworkEvents(c->sock, c->sock_ev, &ne) == SOCKET_ERROR) {
        return -1;
      }
      return 1;
    }
    if (wr == WSA_WAIT_TIMEOUT) {
      return 0;
    }
    return -1;
  }
}

/* Non-blocking recv bounded by monotonic deadline (0 = infinite).
 * Returns > 0 bytes, 0 EOF, -2 timeout, -3 woken (socket intact & reusable), -1 error. */
static int win_recv_timed(PionWinConn *c, char *buf, int cap, ULONGLONG deadline, int allow_wake, int *out_wsa) {
  for (;;) {
    int n = recv(c->sock, buf, cap, 0);
    if (n >= 0) {
      return n;
    }
    int werr = WSAGetLastError();
    if (werr == WSAEINTR) {
      continue;
    }
    if (werr == WSAEWOULDBLOCK) {
      int pr = win_wait_sock_ex(c, 0, allow_wake, deadline);
      if (pr == -3) {
        return -3;
      }
      if (pr == 0) {
        return -2;
      }
      if (pr < 0) {
        if (out_wsa) *out_wsa = WSAGetLastError();
        return -1;
      }
      continue;
    }
    if (out_wsa) *out_wsa = werr;
    return -1;
  }
}

/* Flushes any queued outbound handshake/renegotiate bytes on c->tx_buf.
 * Returns 0 when flushed, -2 on timeout / -3 on wake (remaining bytes preserved), -1 on error. */
static int win_flush_tx_timed(PionWinConn *c, ULONGLONG deadline, int allow_wake, int *out_wsa) {
  while (c->tx_off < c->tx_len) {
    size_t rem = c->tx_len - c->tx_off;
    int chunk = (rem > 65536) ? 65536 : (int)rem;
    int n = send(c->sock, (const char *)(c->tx_buf + c->tx_off), chunk, 0);
    if (n > 0) {
      c->tx_off += (size_t)n;
      continue;
    }
    int werr = (n < 0) ? WSAGetLastError() : WSAECONNRESET;
    if (werr == WSAEINTR) {
      continue;
    }
    if (werr == WSAEWOULDBLOCK) {
      int pr = win_wait_sock_ex(c, 1, allow_wake, deadline);
      if (pr == -3) {
        return -3;
      }
      if (pr == 0) {
        return -2;
      }
      if (pr < 0) {
        if (out_wsa) *out_wsa = WSAGetLastError();
        return -1;
      }
      continue;
    }
    if (out_wsa) *out_wsa = werr;
    return -1;
  }
  free(c->tx_buf);
  c->tx_buf = NULL;
  c->tx_off = 0;
  c->tx_len = 0;
  return 0;
}

/* Sends buf[0..len] with monotonic deadline, queueing any unsent tail into c->tx_buf on timeout (-2) or wake (-3). */
static int win_send_or_queue(
    PionWinConn *c, const uint8_t *buf, size_t len, ULONGLONG deadline, int allow_wake, int *out_wsa) {
  size_t off = 0;
  while (off < len) {
    int chunk = (len - off > 65536) ? 65536 : (int)(len - off);
    int n = send(c->sock, (const char *)(buf + off), chunk, 0);
    if (n > 0) {
      off += (size_t)n;
      continue;
    }
    int werr = (n < 0) ? WSAGetLastError() : WSAECONNRESET;
    if (werr == WSAEINTR) {
      continue;
    }
    if (werr == WSAEWOULDBLOCK) {
      int pr = win_wait_sock_ex(c, 1, allow_wake, deadline);
      if (pr == 0 || pr == -3) {
        size_t left = len - off;
        uint8_t *q = (uint8_t *)malloc(left);
        if (!q) {
          if (out_wsa) *out_wsa = WSA_NOT_ENOUGH_MEMORY;
          return -1;
        }
        memcpy(q, buf + off, left);
        free(c->tx_buf);
        c->tx_buf = q;
        c->tx_off = 0;
        c->tx_len = left;
        return (pr == -3) ? -3 : -2;
      }
      if (pr < 0) {
        if (out_wsa) *out_wsa = WSAGetLastError();
        return -1;
      }
      continue;
    }
    if (out_wsa) *out_wsa = werr;
    return -1;
  }
  return 0;
}

/* Non-blocking send_all bounded by monotonic deadline (0 = infinite).
 * Returns 0 on success, -2 on timeout, -1 on error. */
static int win_send_all_timed(
    PionWinConn *c, const uint8_t *buf, size_t len, ULONGLONG deadline, int allow_wake, int *out_wsa) {
  size_t off = 0;
  while (off < len) {
    if (allow_wake && InterlockedCompareExchange(&c->io_cancelled, 0, 0)) return -3;
    int chunk = (len - off > 65536) ? 65536 : (int)(len - off);
    int n = send(c->sock, (const char *)(buf + off), chunk, 0);
    if (n > 0) {
      off += (size_t)n;
      continue;
    }
    int werr = (n < 0) ? WSAGetLastError() : WSAECONNRESET;
    if (werr == WSAEINTR) {
      continue;
    }
    if (werr == WSAEWOULDBLOCK) {
#ifdef PION_TLS_TEST_WRITE_WAIT
    extern void pion_tls_e2e_note_write_wait(void);
    pion_tls_e2e_note_write_wait();
#endif
      int pr = win_wait_sock_ex(c, 1, allow_wake, deadline);
      if (pr == 0) {
        return -2;
      }
      if (pr == -3) return -3;
      if (pr < 0) {
        if (out_wsa) *out_wsa = WSAGetLastError();
        return -1;
      }
      continue;
    }
    if (out_wsa) *out_wsa = werr;
    return -1;
  }
  return 0;
}

static int win_validate_alpn_csv(const char *csv, char *err_buf, int32_t err_cap) {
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
  return 0;
}

#ifdef SECBUFFER_APPLICATION_PROTOCOLS
static uint8_t *win_build_alpn_ext(const char *csv, uint32_t *out_len) {
  *out_len = 0;
  if (!csv || !csv[0]) {
    return NULL;
  }
  size_t list_len = 0;
  const char *p = csv;
  while (*p) {
    const char *comma = strchr(p, ',');
    size_t len = comma ? (size_t)(comma - p) : strlen(p);
    if (len == 0 || len > 255) {
      return NULL;
    }
    list_len += 1 + len;
    if (!comma) break;
    p = comma + 1;
  }
  if (list_len == 0 || list_len > 65535) {
    return NULL;
  }
  /* Wire layout per MSDN SECBUFFER_APPLICATION_PROTOCOLS:
   *   uint32_t total_ext_bytes (4 + 2 + list_len)
   *   uint32_t SecApplicationProtocolNegotiationExt_ALPN (2)
   *   uint16_t list_len
   *   [uint8_t proto_len, proto_bytes...]...
   */
  uint32_t total = (uint32_t)(4 + 4 + 2 + list_len);
  uint8_t *buf = (uint8_t *)malloc(total);
  if (!buf) {
    return NULL;
  }
  uint32_t ext_size = (uint32_t)(4 + 2 + list_len);
  uint32_t ext_id = 2; /* SecApplicationProtocolNegotiationExt_ALPN */
  uint16_t list_len16 = (uint16_t)list_len;
  memcpy(buf, &ext_size, 4);
  memcpy(buf + 4, &ext_id, 4);
  memcpy(buf + 8, &list_len16, 2);
  size_t pos = 10;
  p = csv;
  while (*p) {
    const char *comma = strchr(p, ',');
    size_t len = comma ? (size_t)(comma - p) : strlen(p);
    buf[pos++] = (uint8_t)len;
    memcpy(buf + pos, p, len);
    pos += len;
    if (!comma) break;
    p = comma + 1;
  }
  *out_len = total;
  return buf;
}
#endif

static int ensure_enc_cap(PionWinConn *c, size_t need) {
  if (need <= c->enc_cap) {
    return 1;
  }
  size_t ncap = c->enc_cap ? c->enc_cap * 2 : 32768;
  while (ncap < need) {
    ncap *= 2;
  }
  uint8_t *p = (uint8_t *)realloc(c->enc_buf, ncap);
  if (!p) {
    return 0;
  }
  c->enc_buf = p;
  c->enc_cap = ncap;
  return 1;
}

static int append_dec(PionWinConn *c, const uint8_t *data, size_t len) {
  if (len == 0) {
    return 1;
  }
  size_t unread = c->dec_len - c->dec_off;
  if (c->dec_off > 0 && unread > 0) {
    memmove(c->dec_buf, c->dec_buf + c->dec_off, unread);
  }
  c->dec_off = 0;
  c->dec_len = unread;
  if (unread + len > c->dec_cap) {
    size_t ncap = c->dec_cap ? c->dec_cap * 2 : 32768;
    while (ncap < unread + len) {
      ncap *= 2;
    }
    uint8_t *p = (uint8_t *)realloc(c->dec_buf, ncap);
    if (!p) {
      return 0;
    }
    c->dec_buf = p;
    c->dec_cap = ncap;
  }
  memcpy(c->dec_buf + c->dec_len, data, len);
  c->dec_len += len;
  return 1;
}

static WCHAR *utf8_to_wide(const char *s) {
  if (!s) {
    return NULL;
  }
  int n = MultiByteToWideChar(CP_UTF8, 0, s, -1, NULL, 0);
  if (n <= 0) {
    return NULL;
  }
  WCHAR *w = (WCHAR *)malloc((size_t)n * sizeof(WCHAR));
  if (!w) {
    return NULL;
  }
  MultiByteToWideChar(CP_UTF8, 0, s, -1, w, n);
  return w;
}

static HCERTSTORE load_pem_cert_store(const char *path, char *err_buf, size_t err_cap) {
  FILE *f = fopen(path, "rb");
  if (!f) {
    snprintf(err_buf, err_cap, "cannot open SSL_CERT_FILE `%s`", path);
    return NULL;
  }
  fseek(f, 0, SEEK_END);
  long sz = ftell(f);
  fseek(f, 0, SEEK_SET);
  if (sz <= 0) {
    fclose(f);
    snprintf(err_buf, err_cap, "empty SSL_CERT_FILE `%s`", path);
    return NULL;
  }
  char *pem = (char *)malloc((size_t)sz + 1);
  if (!pem) {
    fclose(f);
    snprintf(err_buf, err_cap, "out of memory");
    return NULL;
  }
  size_t rd = fread(pem, 1, (size_t)sz, f);
  fclose(f);
  pem[rd] = '\0';

  HCERTSTORE store = CertOpenStore(CERT_STORE_PROV_MEMORY, 0, 0, 0, NULL);
  if (!store) {
    free(pem);
    snprintf(err_buf, err_cap, "CertOpenStore failed");
    return NULL;
  }

  int count = 0;
  const char *p = pem;
  const char *begin_marker = "-----BEGIN CERTIFICATE-----";
  const char *end_marker = "-----END CERTIFICATE-----";
  while ((p = strstr(p, begin_marker)) != NULL) {
    const char *e = strstr(p, end_marker);
    if (!e) {
      break;
    }
    e += strlen(end_marker);
    DWORD blen = (DWORD)(e - p);
    DWORD der_len = 0;
    if (CryptStringToBinaryA(p, blen, CRYPT_STRING_BASE64HEADER, NULL, &der_len, NULL, NULL)) {
      BYTE *der = (BYTE *)malloc(der_len);
      if (der) {
        if (CryptStringToBinaryA(p, blen, CRYPT_STRING_BASE64HEADER, der, &der_len, NULL, NULL)) {
          if (CertAddEncodedCertificateToStore(
                  store, X509_ASN_ENCODING | PKCS_7_ASN_ENCODING, der, der_len, CERT_STORE_ADD_ALWAYS, NULL)) {
            count++;
          }
        }
        free(der);
      }
    }
    p = e;
  }
  free(pem);
  if (count == 0) {
    CertCloseStore(store, 0);
    snprintf(err_buf, err_cap, "no certificates found in SSL_CERT_FILE `%s`", path);
    return NULL;
  }
  return store;
}

static int verify_peer_cert(PionWinConn *c, const char *host, char *err_buf, size_t err_cap) {
  PCCERT_CONTEXT peer_cert = NULL;
  SECURITY_STATUS ss = QueryContextAttributesW(&c->ctxt, SECPKG_ATTR_REMOTE_CERT_CONTEXT, &peer_cert);
  if (ss != SEC_E_OK || !peer_cert) {
    snprintf(err_buf, err_cap, "missing remote certificate (0x%08lx)", (unsigned long)ss);
    return 0;
  }

  HCERTSTORE custom_store = NULL;
  HCERTCHAINENGINE engine = NULL;
  const char *ca_file = getenv("SSL_CERT_FILE");
  if (ca_file && ca_file[0]) {
    custom_store = load_pem_cert_store(ca_file, err_buf, err_cap);
    if (!custom_store) {
      CertFreeCertificateContext(peer_cert);
      return 0;
    }
    CERT_CHAIN_ENGINE_CONFIG cfg;
    memset(&cfg, 0, sizeof(cfg));
    cfg.cbSize = sizeof(cfg);
    cfg.hExclusiveRoot = custom_store;
    if (!CertCreateCertificateChainEngine(&cfg, &engine)) {
      snprintf(err_buf, err_cap, "CertCreateCertificateChainEngine failed (%lu)", (unsigned long)GetLastError());
      CertCloseStore(custom_store, 0);
      CertFreeCertificateContext(peer_cert);
      return 0;
    }
  }

  CERT_CHAIN_PARA chain_para;
  memset(&chain_para, 0, sizeof(chain_para));
  chain_para.cbSize = sizeof(chain_para);

  PCCERT_CHAIN_CONTEXT chain_ctx = NULL;
  BOOL ok = CertGetCertificateChain(
      engine, peer_cert, NULL, peer_cert->hCertStore, &chain_para, 0, NULL, &chain_ctx);
  if (!ok || !chain_ctx) {
    snprintf(err_buf, err_cap, "CertGetCertificateChain failed (%lu)", (unsigned long)GetLastError());
    if (engine) CertFreeCertificateChainEngine(engine);
    if (custom_store) CertCloseStore(custom_store, 0);
    CertFreeCertificateContext(peer_cert);
    return 0;
  }

  /* Fail closed: an empty or unconvertible name would make the policy skip
   * the host check and accept any certificate a trusted CA issued. */
  WCHAR *host_w = (host && host[0]) ? utf8_to_wide(host) : NULL;
  if (!host_w || !host_w[0]) {
    free(host_w);
    snprintf(err_buf, err_cap, "empty host name: verifying the peer needs the name it should have");
    CertFreeCertificateChain(chain_ctx);
    if (engine) CertFreeCertificateChainEngine(engine);
    if (custom_store) CertCloseStore(custom_store, 0);
    CertFreeCertificateContext(peer_cert);
    return 0;
  }
  SSL_EXTRA_CERT_CHAIN_POLICY_PARA ssl_para;
  memset(&ssl_para, 0, sizeof(ssl_para));
  ssl_para.cbSize = sizeof(ssl_para);
  ssl_para.dwAuthType = AUTHTYPE_SERVER;
  ssl_para.pwszServerName = host_w;

  CERT_CHAIN_POLICY_PARA policy_para;
  memset(&policy_para, 0, sizeof(policy_para));
  policy_para.cbSize = sizeof(policy_para);
  policy_para.pvExtraPolicyPara = &ssl_para;

  CERT_CHAIN_POLICY_STATUS policy_status;
  memset(&policy_status, 0, sizeof(policy_status));
  policy_status.cbSize = sizeof(policy_status);

  int verified = 0;
  if (!CertVerifyCertificateChainPolicy(CERT_CHAIN_POLICY_SSL, chain_ctx, &policy_para, &policy_status)) {
    snprintf(err_buf, err_cap, "CertVerifyCertificateChainPolicy failed (%lu)", (unsigned long)GetLastError());
  } else if (policy_status.dwError != 0) {
    snprintf(err_buf, err_cap, "policy error 0x%08lx", (unsigned long)policy_status.dwError);
  } else {
    verified = 1;
  }

  free(host_w);
  CertFreeCertificateChain(chain_ctx);
  if (engine) CertFreeCertificateChainEngine(engine);
  if (custom_store) CertCloseStore(custom_store, 0);
  CertFreeCertificateContext(peer_cert);
  return verified;
}

/* TCP_INFO_v0 of SIO_TCP_INFO (Windows 10 1703), which mstcpip.h only declares
 * for that target version. */
#define WIN_SIO_TCP_INFO _WSAIORW(IOC_VENDOR, 39)
#define WIN_TCP_FIN_WAIT_2 6
#define WIN_TCP_TIME_WAIT 10
typedef struct {
  DWORD state;
  DWORD mss;
  ULONG64 connection_ms;
  BOOLEAN timestamps;
  ULONG rtt_us;
  ULONG min_rtt_us;
  ULONG in_flight;
  ULONG cwnd;
  ULONG snd_wnd;
  ULONG rcv_wnd;
  ULONG rcv_buf;
  ULONG64 bytes_out;
  ULONG64 bytes_in;
  ULONG reordered;
  ULONG retransmitted;
  ULONG fast_retransmits;
  ULONG dup_acks;
  ULONG timeouts;
  UCHAR syn_retransmits;
} WinTcpInfo;

static int win_tcp_info(SOCKET sock, WinTcpInfo *info) {
  DWORD version = 0;
  DWORD n = 0;
  return WSAIoctl(sock, WIN_SIO_TCP_INFO, &version, sizeof version, info, sizeof *info, &n, NULL, NULL) == 0;
}

/* closesocket() on a socket that holds unread data, or that receives some
 * later, resets the connection and drops what was not sent yet: a TLS 1.3
 * client that writes and closes before it read the server's session tickets
 * loses the end of what it wrote.
 *
 * Call before close_notify is sent: 0 when a plain close loses nothing, which
 * is the case after the response to everything written was read. With nothing
 * in flight, data can only be left when the peer's window has no room. */
static int win_linger_needed(SOCKET sock) {
  u_long unread = 0;
  WinTcpInfo info;
  if (ioctlsocket(sock, FIONREAD, &unread) == 0 && unread > 0) {
    return 1;
  }
  return !win_tcp_info(sock, &info) || info.in_flight > 0 || info.snd_wnd < info.mss;
}

/* Ends the sending direction, then discards what arrives until the peer's
 * system has everything (it acknowledged the FIN), the peer closes, or the
 * deadline passes. The caller closes the socket. recv() does not block: every
 * handshake that succeeds leaves the socket non-blocking and bound to an event,
 * and Windows refuses to make it blocking again while it is. */
static void win_linger(SOCKET sock, ULONGLONG deadline) {
  char sink[16384];
  int step_ms = 0;
  if (shutdown(sock, SD_SEND) != 0) {
    return;
  }
  while (GetTickCount64() < deadline) {
    int n = recv(sock, sink, sizeof sink, 0);
    if (n > 0) {
      continue;
    }
    if (n == 0 || WSAGetLastError() != WSAEWOULDBLOCK) {
      return;
    }
    WinTcpInfo info;
    if (win_tcp_info(sock, &info) && (info.state == WIN_TCP_FIN_WAIT_2 || info.state == WIN_TCP_TIME_WAIT)) {
      return;
    }
    /* No event tells that the peer acknowledged: look again after a short wait. */
    fd_set fds;
    FD_ZERO(&fds);
    FD_SET(sock, &fds);
    struct timeval tv = {0, step_ms * 1000};
    (void)select(0, &fds, NULL, NULL, &tv);
    step_ms = step_ms == 0 ? 1 : step_ms < 8 ? step_ms * 2 : step_ms;
  }
}

static void free_win_conn(PionWinConn *c) {
  if (!c) {
    return;
  }
  if (c->wake_token != 0) {
    pion_tls_wake_reg_remove(c->wake_token);
    c->wake_token = 0;
  }
  if (c->has_ctxt) {
    DeleteSecurityContext(&c->ctxt);
    c->has_ctxt = 0;
  }
  if (c->has_cred) {
    FreeCredentialsHandle(&c->cred);
    c->has_cred = 0;
  }
  if (c->owns_sock && c->sock != INVALID_SOCKET) {
    if (c->sock_ev != WSA_INVALID_EVENT) {
      WSAEventSelect(c->sock, NULL, 0);
    }
    closesocket(c->sock);
    c->sock = INVALID_SOCKET;
  }
  if (c->sock_ev != WSA_INVALID_EVENT) {
    WSACloseEvent(c->sock_ev);
    c->sock_ev = WSA_INVALID_EVENT;
  }
  if (c->wake_ev != WSA_INVALID_EVENT) {
    WSACloseEvent(c->wake_ev);
    c->wake_ev = WSA_INVALID_EVENT;
  }
  free(c->enc_buf);
  free(c->dec_buf);
  free(c->tx_buf);
  free(c->target_w);
  free(c);
}

static void win_io_error(PionWinConn *c, int werr) {
  int32_t kind = pion_ioerr_kind_from_win32((uint32_t)werr);
  if (kind > 0) {
    c->last_io_kind = kind;
    c->last_io_code = werr;
  }
}

/* Returns 1 on handshake completion, -2 on resumable timeout, -3 on resumable wake, 0 on fatal error. */
static int win_handshake_loop(
    PionWinConn *c,
    SECURITY_STATUS init_ss,
    const char *host,
    int32_t port,
    ULONGLONG deadline,
    int allow_wake,
    char *err_buf,
    int32_t err_cap) {
  ULONG req_flags = ISC_REQ_SEQUENCE_DETECT | ISC_REQ_REPLAY_DETECT | ISC_REQ_CONFIDENTIALITY |
                    ISC_REQ_ALLOCATE_MEMORY | ISC_REQ_STREAM | ISC_REQ_MANUAL_CRED_VALIDATION;
  ULONG out_flags = 0;
  SECURITY_STATUS ss = init_ss;

  while (
      c->tx_off < c->tx_len ||
      ss == SEC_I_CONTINUE_NEEDED ||
      ss == SEC_E_INCOMPLETE_MESSAGE ||
      ss == SEC_I_INCOMPLETE_CREDENTIALS) {
    if (c->tx_off < c->tx_len) {
      int werr = 0;
      int fr = win_flush_tx_timed(c, deadline, allow_wake, &werr);
      if (fr == -2 || fr == -3) {
        c->reneg_ss = ss;
        return fr;
      }
      if (fr != 0) {
        if (c->in_renegotiate) win_io_error(c, werr);
        set_err(err_buf, err_cap, "TLS handshake with %s failed: send error (WSA %d)", host ? host : "", werr);
        return 0;
      }
    }
    if (ss == SEC_E_OK) {
      break;
    }
    if (c->enc_len == 0 || ss == SEC_E_INCOMPLETE_MESSAGE) {
      if (!ensure_enc_cap(c, c->enc_len + 16384)) {
        set_err(err_buf, err_cap, "out of memory");
        return 0;
      }
      int werr = 0;
      int n = win_recv_timed(
          c, (char *)(c->enc_buf + c->enc_len), (int)(c->enc_cap - c->enc_len), deadline, allow_wake, &werr);
      if (n == -2 || n == -3) {
        c->reneg_ss = ss;
        return n;
      }
      if (n <= 0) {
        if (c->in_renegotiate) {
          if (n == 0) c->last_io_kind = PION_IOERR_UNEXPECTED_EOF;
          else win_io_error(c, werr);
        }
        if (n == 0) set_err(err_buf, err_cap, "TLS handshake with %s failed: peer closed", host ? host : "");
        else set_err(err_buf, err_cap, "TLS handshake with %s failed: receive error (WSA %d)", host ? host : "", werr);
        return 0;
      }
      c->enc_len += (size_t)n;
    }

    SecBuffer in_bufs[2];
    in_bufs[0].pvBuffer = c->enc_buf;
    in_bufs[0].cbBuffer = (unsigned long)c->enc_len;
    in_bufs[0].BufferType = SECBUFFER_TOKEN;
    in_bufs[1].pvBuffer = NULL;
    in_bufs[1].cbBuffer = 0;
    in_bufs[1].BufferType = SECBUFFER_EMPTY;
    SecBufferDesc in_desc;
    in_desc.cBuffers = 2;
    in_desc.pBuffers = in_bufs;
    in_desc.ulVersion = SECBUFFER_VERSION;

    SecBuffer out_bufs[1];
    out_bufs[0].pvBuffer = NULL;
    out_bufs[0].BufferType = SECBUFFER_TOKEN;
    out_bufs[0].cbBuffer = 0;
    SecBufferDesc out_desc;
    out_desc.cBuffers = 1;
    out_desc.pBuffers = out_bufs;
    out_desc.ulVersion = SECBUFFER_VERSION;

    ss = InitializeSecurityContextW(
        &c->cred, &c->ctxt, c->target_w, req_flags, 0, 0, &in_desc, 0, NULL, &out_desc, &out_flags, NULL);

    if (ss == SEC_E_INCOMPLETE_MESSAGE) {
      continue;
    }

    int send_res = 0;
    int send_werr = 0;
    if (out_bufs[0].pvBuffer) {
      if (out_bufs[0].cbBuffer > 0) {
        send_res = win_send_or_queue(
            c, (const uint8_t *)out_bufs[0].pvBuffer, out_bufs[0].cbBuffer, deadline, allow_wake, &send_werr);
      }
      FreeContextBuffer(out_bufs[0].pvBuffer);
    }

    if (in_bufs[1].BufferType == SECBUFFER_EXTRA && in_bufs[1].cbBuffer > 0) {
      size_t extra = (size_t)in_bufs[1].cbBuffer;
      memmove(c->enc_buf, c->enc_buf + (c->enc_len - extra), extra);
      c->enc_len = extra;
    } else if (ss == SEC_E_OK || ss == SEC_I_CONTINUE_NEEDED) {
      c->enc_len = 0;
    }

    if (send_res == -2 || send_res == -3) {
      c->reneg_ss = ss;
      return send_res;
    }
    if (send_res != 0) {
      set_err(err_buf, err_cap, "TLS handshake with %s failed: send error (WSA %d)", host ? host : "", send_werr);
      return 0;
    }

    if (ss != SEC_E_OK && ss != SEC_I_CONTINUE_NEEDED && ss != SEC_I_INCOMPLETE_CREDENTIALS) {
      if (port >= 0) {
        set_err(err_buf, err_cap, "TLS handshake with %s:%d failed (0x%08lx)", host ? host : "", (int)port, (unsigned long)ss);
      } else {
        set_err(err_buf, err_cap, "TLS handshake with %s failed (0x%08lx)", host ? host : "", (unsigned long)ss);
      }
      return 0;
    }
  }
  return 1;
}

static int win_resume_renegotiate(
    PionWinConn *c, ULONGLONG deadline, int allow_wake, char *err_buf, int32_t err_cap) {
  int hlr = win_handshake_loop(c, c->reneg_ss, "", -1, deadline, allow_wake, err_buf, err_cap);
  if (hlr == -2 || hlr == -3) {
    return hlr;
  }
  if (hlr != 1) {
    c->in_renegotiate = 0;
    c->io_err = 1;
    return -1;
  }
  c->in_renegotiate = 0;
  QueryContextAttributesW(&c->ctxt, SECPKG_ATTR_STREAM_SIZES, &c->sizes);
  return 0;
}

#include "tls_cancel.h"

static void win_cancel_io(void *target) {
  PionWinConn *c = target;
  InterlockedExchange(&c->io_cancelled, 1);
  WSASetEvent(c->wake_ev);
}

static void *win_client_handshake(
    SOCKET sock,
    const char *host,
    int32_t port,
    int32_t verify_cert,
    ULONGLONG hs_deadline,
    const char *alpn_csv,
    char *err_buf,
    int32_t err_cap, int64_t cancel_token) {
  int attached = 0;
  /* Fail closed, before the socket is touched: verification needs the name
   * to verify the peer against (the policy check below refuses an empty one
   * too). (Pion checks first; this holds whoever the caller.) */
  if (verify_cert && !(host && host[0])) {
    set_err(err_buf, err_cap, "empty host name: verifying the peer needs the name it should have");
    return NULL;
  }
  ensure_wsa();
  if (win_validate_alpn_csv(alpn_csv, err_buf, err_cap) != 0) {
    return NULL;
  }
  PionWinConn *c = (PionWinConn *)calloc(1, sizeof(PionWinConn));
  if (!c) {
    set_err(err_buf, err_cap, "out of memory");
    return NULL;
  }
  c->sock = sock;
  c->sock_ev = WSACreateEvent();
  c->wake_ev = WSACreateEvent();
  c->owns_sock = 0;
  if (c->sock_ev == WSA_INVALID_EVENT || c->wake_ev == WSA_INVALID_EVENT) {
    set_err(err_buf, err_cap, "TLS wake event setup failed (WSA %d)", WSAGetLastError());
    free_win_conn(c);
    return NULL;
  }

  /* Only switch to non-blocking before the handshake when enforcing a deadline
   * (pion_tls_connect_ex, which closes sock on failure). For hs_deadline == 0
   * (including pion_tls_wrap_fd), leave the caller's socket mode untouched until
   * ownership transfers on success so failures preserve both blocking and
   * non-blocking sockets cleanly. */
  if (cancel_token) {
    if (WSAEventSelect(sock, c->sock_ev, FD_READ | FD_WRITE | FD_CLOSE) == SOCKET_ERROR) {
      set_err(err_buf, err_cap, "TLS wake event bind failed (WSA %d)", WSAGetLastError());
      goto fail;
    }
    c->nb_set = 1;
    attached = tls_cancel_attach((void *)(intptr_t)cancel_token, win_cancel_io, c);
    if (!attached) {
      set_err(err_buf, err_cap, "TLS handshake cancelled");
      goto fail;
    }
  } else if (hs_deadline > 0) {
    if (win_set_nonblocking(sock, 1) != 0) {
      set_err(err_buf, err_cap, "TLS socket setup failed (WSA %d)", WSAGetLastError());
      free_win_conn(c);
      return NULL;
    }
    c->nb_set = 1;
  }

  SECURITY_STATUS ss;
#ifdef SCH_CREDENTIALS_VERSION
  TLS_PARAMETERS tls_params;
  memset(&tls_params, 0, sizeof(tls_params));
  tls_params.grbitDisabledProtocols =
      SP_PROT_SSL2_CLIENT | SP_PROT_SSL3_CLIENT | SP_PROT_TLS1_0_CLIENT | SP_PROT_TLS1_1_CLIENT;
  SCH_CREDENTIALS cred_cfg;
  memset(&cred_cfg, 0, sizeof(cred_cfg));
  cred_cfg.dwVersion = SCH_CREDENTIALS_VERSION;
  cred_cfg.dwFlags = SCH_CRED_MANUAL_CRED_VALIDATION | SCH_CRED_NO_DEFAULT_CREDS | SCH_USE_STRONG_CRYPTO;
  cred_cfg.cTlsParameters = 1;
  cred_cfg.pTlsParameters = &tls_params;
  ss = AcquireCredentialsHandleW(
      NULL, (LPWSTR)UNISP_NAME_W, SECPKG_CRED_OUTBOUND, NULL, &cred_cfg, NULL, NULL, &c->cred, NULL);
#else
  SCHANNEL_CRED cred_cfg;
  memset(&cred_cfg, 0, sizeof(cred_cfg));
  cred_cfg.dwVersion = SCHANNEL_CRED_VERSION;
  cred_cfg.grbitEnabledProtocols = 0;
  cred_cfg.dwFlags = SCH_CRED_MANUAL_CRED_VALIDATION | SCH_CRED_NO_DEFAULT_CREDS | SCH_USE_STRONG_CRYPTO;
  ss = AcquireCredentialsHandleW(
      NULL, (LPWSTR)UNISP_NAME_W, SECPKG_CRED_OUTBOUND, NULL, &cred_cfg, NULL, NULL, &c->cred, NULL);
#endif
  if (ss != SEC_E_OK) {
    set_err(err_buf, err_cap, "AcquireCredentialsHandleW failed (0x%08lx)", (unsigned long)ss);
    goto fail;
  }
  c->has_cred = 1;

  if (hs_deadline > 0 && GetTickCount64() >= hs_deadline) {
    set_err(err_buf, err_cap, "TLS handshake with %s timed out", host ? host : "");
    goto fail;
  }

  c->target_w = (!is_ip_literal(host) && host && host[0]) ? utf8_to_wide(host) : NULL;
  ULONG req_flags = ISC_REQ_SEQUENCE_DETECT | ISC_REQ_REPLAY_DETECT | ISC_REQ_CONFIDENTIALITY |
                    ISC_REQ_ALLOCATE_MEMORY | ISC_REQ_STREAM | ISC_REQ_MANUAL_CRED_VALIDATION;
  ULONG out_flags = 0;

  SecBuffer out_bufs[1];
  out_bufs[0].pvBuffer = NULL;
  out_bufs[0].BufferType = SECBUFFER_TOKEN;
  out_bufs[0].cbBuffer = 0;
  SecBufferDesc out_desc;
  out_desc.cBuffers = 1;
  out_desc.pBuffers = out_bufs;
  out_desc.ulVersion = SECBUFFER_VERSION;

  SecBufferDesc *in_desc_ptr = NULL;
#ifdef SECBUFFER_APPLICATION_PROTOCOLS
  uint32_t alpn_ext_len = 0;
  uint8_t *alpn_ext = NULL;
  if (alpn_csv && alpn_csv[0]) {
    alpn_ext = win_build_alpn_ext(alpn_csv, &alpn_ext_len);
    if (!alpn_ext || alpn_ext_len == 0) {
      set_err(err_buf, err_cap, "failed to encode ALPN extension");
      goto fail;
    }
  }
  SecBuffer alpn_bufs[1];
  SecBufferDesc alpn_desc;
  if (alpn_ext && alpn_ext_len > 0) {
    alpn_bufs[0].pvBuffer = alpn_ext;
    alpn_bufs[0].cbBuffer = alpn_ext_len;
    alpn_bufs[0].BufferType = SECBUFFER_APPLICATION_PROTOCOLS;
    alpn_desc.ulVersion = SECBUFFER_VERSION;
    alpn_desc.cBuffers = 1;
    alpn_desc.pBuffers = alpn_bufs;
    in_desc_ptr = &alpn_desc;
  }
#endif

  ss = InitializeSecurityContextW(
      &c->cred, NULL, c->target_w, req_flags, 0, 0, in_desc_ptr, 0, &c->ctxt, &out_desc, &out_flags, NULL);
#ifdef SECBUFFER_APPLICATION_PROTOCOLS
  free(alpn_ext);
#endif
  if (ss != SEC_I_CONTINUE_NEEDED && ss != SEC_E_OK) {
    set_err(err_buf, err_cap, "TLS handshake with %s failed (0x%08lx)", host ? host : "", (unsigned long)ss);
    goto fail;
  }
  c->has_ctxt = 1;

  if (out_bufs[0].pvBuffer) {
    int sr = 0;
    int werr = 0;
    if (out_bufs[0].cbBuffer > 0) {
      sr = win_send_all_timed(
          c, (const uint8_t *)out_bufs[0].pvBuffer, out_bufs[0].cbBuffer, hs_deadline, attached ? 2 : 0, &werr);
    }
    FreeContextBuffer(out_bufs[0].pvBuffer);
    if (sr != 0) {
      if (sr == -2) {
        set_err(err_buf, err_cap, "TLS handshake with %s timed out", host ? host : "");
      } else {
        set_err(err_buf, err_cap, "TLS handshake with %s failed: send error (WSA %d)", host ? host : "", werr);
      }
      goto fail;
    }
  }

  int hlr = win_handshake_loop(c, ss, host, port, hs_deadline, attached ? 2 : 0, err_buf, err_cap);
  if (hlr != 1) {
    if (hlr == -2) {
      set_err(err_buf, err_cap, "TLS handshake with %s timed out", host ? host : "");
    }
    goto fail;
  }
  if (hs_deadline > 0 && GetTickCount64() >= hs_deadline) {
    set_err(err_buf, err_cap, "TLS handshake with %s timed out", host ? host : "");
    goto fail;
  }

#ifdef SECPKG_ATTR_APPLICATION_PROTOCOL
  {
    SecPkgContext_ApplicationProtocol ap;
    memset(&ap, 0, sizeof(ap));
    if (QueryContextAttributesW(&c->ctxt, SECPKG_ATTR_APPLICATION_PROTOCOL, &ap) == SEC_E_OK &&
        ap.ProtoNegoStatus == SecApplicationProtocolNegotiationStatus_Success &&
        ap.ProtocolIdSize > 0) {
      size_t take = (size_t)ap.ProtocolIdSize;
      if (take >= sizeof(c->alpn)) take = sizeof(c->alpn) - 1;
      memcpy(c->alpn, ap.ProtocolId, take);
      c->alpn[take] = '\0';
    }
  }
#endif

  SecPkgContext_ConnectionInfo ci;
  memset(&ci, 0, sizeof(ci));
  if (QueryContextAttributesW(&c->ctxt, SECPKG_ATTR_CONNECTION_INFO, &ci) == SEC_E_OK) {
    if (ci.dwProtocol & SP_PROT_TLS1_3_CLIENT) {
      copy_cstr("TLSv1.3", c->protocol, (int32_t)sizeof(c->protocol));
    } else if (ci.dwProtocol & SP_PROT_TLS1_2_CLIENT) {
      copy_cstr("TLSv1.2", c->protocol, (int32_t)sizeof(c->protocol));
    } else {
      set_err(err_buf, err_cap, "TLS handshake with %s failed: negotiated protocol below TLS 1.2 (0x%lx)", host ? host : "", (unsigned long)ci.dwProtocol);
      goto fail;
    }
    snprintf(c->cipher, sizeof(c->cipher), "SCHANNEL_0x%x_%lu", (unsigned int)ci.aiCipher, (unsigned long)ci.dwCipherStrength);
  } else {
    copy_cstr("TLSv1.2", c->protocol, (int32_t)sizeof(c->protocol));
    copy_cstr("SCHANNEL", c->cipher, (int32_t)sizeof(c->cipher));
  }

  if (verify_cert) {
    char verr[256] = {0};
    if (!verify_peer_cert(c, host ? host : "", verr, sizeof(verr))) {
      if (port >= 0) {
        set_err(
            err_buf,
            err_cap,
            "TLS handshake with %s:%d failed (certificate verify error: %s)",
            host ? host : "",
            (int)port,
            verr);
      } else {
        set_err(
            err_buf,
            err_cap,
            "TLS handshake with %s failed (certificate verify error: %s)",
            host ? host : "",
            verr);
      }
      goto fail;
    }
  }

  ss = QueryContextAttributesW(&c->ctxt, SECPKG_ATTR_STREAM_SIZES, &c->sizes);
  if (ss != SEC_E_OK) {
    set_err(err_buf, err_cap, "QueryContextAttributes(STREAM_SIZES) failed (0x%08lx)", (unsigned long)ss);
    goto fail;
  }
  if (hs_deadline > 0 && GetTickCount64() >= hs_deadline) {
    set_err(err_buf, err_cap, "TLS handshake with %s timed out", host ? host : "");
    goto fail;
  }
  if (hs_deadline == 0 && !attached) {
    if (win_set_nonblocking(sock, 1) != 0) {
      set_err(err_buf, err_cap, "TLS socket setup failed (WSA %d)", WSAGetLastError());
      goto fail;
    }
    c->nb_set = 1;
  }
  c->wake_token = pion_tls_wake_reg_add(c);
  if (c->wake_token == 0) {
    set_err(err_buf, err_cap, "out of memory");
    goto fail;
  }
  if (!attached && WSAEventSelect(sock, c->sock_ev, FD_READ | FD_WRITE | FD_CLOSE) == SOCKET_ERROR) {
    set_err(err_buf, err_cap, "TLS wake event bind failed (WSA %d)", WSAGetLastError());
    goto fail;
  }

  if (attached && pion_tls_cancel_finish(cancel_token)) {
    attached = 0;
    set_err(err_buf, err_cap, "TLS handshake cancelled");
    goto fail;
  }
  c->owns_sock = 1;
  return c;

fail:
  if (attached) pion_tls_cancel_finish(cancel_token);
  /* The socket stays the caller's: give it back in blocking mode (an event
   * selection forces non-blocking, so drop it first). */
  if (!c->owns_sock && c->nb_set && c->sock != INVALID_SOCKET) {
    if (c->sock_ev != WSA_INVALID_EVENT) WSAEventSelect(c->sock, NULL, 0);
    (void)win_set_nonblocking(c->sock, 0);
  }
  free_win_conn(c);
  return NULL;
}

#include "tls_win_connect.h"

void *pion_tls_connect_ex(
    const char *host,
    int32_t port,
    int32_t verify_cert,
    int32_t connect_timeout_ms,
    const char *alpn_csv,
    int32_t *out_fd,
    char *err_buf,
    int32_t err_cap) {
  ensure_wsa();
  if (out_fd) {
    *out_fd = -1;
  }
  if (!host || !host[0] || port < 1 || port > 65535) {
    set_err(err_buf, err_cap, "connect to %s:%d failed: invalid host or port", host ? host : "", (int)port);
    return NULL;
  }
  if (win_validate_alpn_csv(alpn_csv, err_buf, err_cap) != 0) {
    return NULL;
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
    set_err(err_buf, err_cap, "connect to %s:%d failed: getaddrinfo %d", host, (int)port, gai);
    return NULL;
  }

  ULONGLONG deadline = connect_timeout_ms > 0 ? GetTickCount64() + (ULONGLONG)connect_timeout_ms : 0;
  int timed_out = 0;
  int last_wsa = 0;
  SOCKET sock = tls_win_connect_addrs(res, connect_timeout_ms, deadline, &timed_out, &last_wsa);
  freeaddrinfo(res);

  if (sock == INVALID_SOCKET) {
    if (timed_out) {
      set_err(err_buf, err_cap, "connect to %s:%d timed out", host, (int)port);
    } else {
      set_err(err_buf, err_cap, "connect to %s:%d failed: WSA error %d", host, (int)port, last_wsa);
    }
    return NULL;
  }

  if (deadline > 0 && GetTickCount64() >= deadline) {
    closesocket(sock);
    set_err(err_buf, err_cap, "TLS handshake with %s:%d timed out", host, (int)port);
    return NULL;
  }

  void *h = win_client_handshake(sock, host, port, verify_cert, deadline, alpn_csv, err_buf, err_cap, 0);
  if (!h) {
    closesocket(sock);
    return NULL;
  }
  if (out_fd) {
    *out_fd = (int32_t)sock;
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
  return win_client_handshake((SOCKET)(uintptr_t)(uint32_t)fd, host ? host : "", -1, verify_cert, 0, NULL, err_buf, err_cap, 0);
}

void *pion_tls_wrap_fd_ex(
    int32_t fd,
    const char *host,
    int32_t port,
    int32_t verify_cert,
    int32_t timeout_ms,
    const char *alpn_csv,
    char *err_buf,
    int32_t err_cap) {
  if (fd < 0) {
    set_err(err_buf, err_cap, "TLS handshake with %s failed: invalid fd %d", host ? host : "", (int)fd);
    return NULL;
  }
  ULONGLONG deadline = timeout_ms > 0 ? GetTickCount64() + (ULONGLONG)timeout_ms : 0;
  return win_client_handshake((SOCKET)(uintptr_t)(uint32_t)fd, host ? host : "", port > 0 ? port : -1, verify_cert,
                              deadline, alpn_csv, err_buf, err_cap, 0);
}

static void win_cancel_write_detach(void *target) {
  ((PionWinConn *)target)->cancel_write = 0;
}

int32_t pion_tls_cancel_write_start(int64_t token, void *h) {
  PionWinConn *c = h;
  if (!c || !tls_cancel_attach((void *)(intptr_t)token, win_cancel_io, c)) return 0;
  ((TlsCancel *)(intptr_t)token)->detach = win_cancel_write_detach;
  c->cancel_write = 1;
  return 1;
}

void *pion_tls_wrap_fd_cancel(
    int32_t fd, const char *host, int32_t port, int32_t verify_cert, int32_t timeout_ms,
    const char *alpn_csv, char *err_buf, int32_t err_cap, int64_t token) {
  if (err_buf && err_cap > 0) err_buf[0] = '\0';
  if (fd < 0) {
    set_err(err_buf, err_cap, "invalid socket descriptor");
    return NULL;
  }
  if (!token) {
    set_err(err_buf, err_cap, "TLS handshake cancelled");
    return NULL;
  }
  ULONGLONG deadline = timeout_ms > 0 ? GetTickCount64() + (ULONGLONG)timeout_ms : 0;
  return win_client_handshake((SOCKET)(uintptr_t)(uint32_t)fd, host ? host : "", port > 0 ? port : -1,
                              verify_cert, deadline, alpn_csv, err_buf, err_cap, token);
}

void *pion_tls_native_connect_cancel(
    const char *host, int32_t port, int32_t verify_cert, int32_t timeout_ms,
    const char *alpn_csv, int32_t *out_fd, char *err_buf, int32_t err_cap, int64_t token) {
  (void)host; (void)port; (void)verify_cert; (void)timeout_ms;
  (void)alpn_csv; (void)token;
  if (out_fd) *out_fd = -1;
  set_err(err_buf, err_cap, "native TLS connect unsupported");
  return NULL;
}

int32_t pion_tls_client_ready(int32_t verify_cert, char *err_buf, int32_t err_cap) {
  (void)verify_cert;
  (void)err_buf;
  (void)err_cap;
  return 0; /* Schannel is part of the system: always there. */
}

/* Test hook of the macOS framework loader; nothing to make fail here. */
int32_t pion_tls_test_fail_load(const char *sym) {
  (void)sym;
  return -1;
}

int32_t pion_tls_native_connect(void) {
  return 0;
}

int32_t pion_tls_protocol(void *h, char *buf, int32_t cap) {
  if (!h) {
    return copy_cstr("", buf, cap);
  }
  PionWinConn *c = (PionWinConn *)h;
  return copy_cstr(c->protocol, buf, cap);
}

int32_t pion_tls_cipher(void *h, char *buf, int32_t cap) {
  if (!h) {
    return copy_cstr("", buf, cap);
  }
  PionWinConn *c = (PionWinConn *)h;
  return copy_cstr(c->cipher, buf, cap);
}

int32_t pion_tls_peer_sni(void *h, char *buf, int32_t cap) {
  (void)h;
  return copy_cstr("", buf, cap);
}

int32_t pion_tls_alpn(void *h, char *buf, int32_t cap) {
  if (!h) {
    return copy_cstr("", buf, cap);
  }
  PionWinConn *c = (PionWinConn *)h;
  return copy_cstr(c->alpn, buf, cap);
}

int32_t pion_tls_set_timeout(void *h, int32_t read_timeout_ms, int32_t write_timeout_ms) {
  if (!h) {
    return -1;
  }
  PionWinConn *c = (PionWinConn *)h;
  c->read_timeout_ms = read_timeout_ms > 0 ? read_timeout_ms : 0;
  c->write_timeout_ms = write_timeout_ms > 0 ? write_timeout_ms : 0;
  return 0;
}

int32_t pion_tls_last_io_error(void *h, int32_t *out_code) {
  PionWinConn *c = (PionWinConn *)h;
  if (out_code) *out_code = c ? c->last_io_code : 0;
  return c ? c->last_io_kind : 0;
}

int32_t pion_tls_write_ex(
    void *h,
    const uint8_t *data,
    int32_t len,
    int32_t timeout_ms,
    char *err_buf,
    int32_t err_cap) {
  PionWinConn *c = (PionWinConn *)h;
  if (c) {
    c->last_io_kind = 0;
    c->last_io_code = 0;
  }
  if (!h) {
    set_err(err_buf, err_cap, "TLS write on closed connection");
    return -1;
  }
  if (len <= 0) {
    return 0;
  }
  if (c->io_err) {
    set_err(err_buf, err_cap, "TLS write: previous transport error");
    return -1;
  }
  int32_t eff = (timeout_ms > 0) ? timeout_ms : ((timeout_ms == 0) ? c->write_timeout_ms : 0);
  ULONGLONG deadline = eff > 0 ? GetTickCount64() + (ULONGLONG)eff : 0;
  if (c->in_renegotiate) {
    int rr = win_resume_renegotiate(c, deadline, c->cancel_write ? 2 : 0, err_buf, err_cap);
    if (rr == -2) {
      set_err(err_buf, err_cap, "TLS write timed out");
      return -1;
    }
    if (rr != 0) {
      return -1;
    }
  }
  if (c->tx_off < c->tx_len) {
    int werr = 0;
    int fr = win_flush_tx_timed(c, deadline, c->cancel_write ? 2 : 0, &werr);
    if (fr != 0) {
      if (fr == -2) {
        set_err(err_buf, err_cap, "TLS write timed out");
      } else {
        win_io_error(c, werr);
        set_err(err_buf, err_cap, "TLS write send failed (WSA %d)", werr);
      }
      return -1;
    }
  }
  size_t max_msg = c->sizes.cbMaximumMessage ? (size_t)c->sizes.cbMaximumMessage : 16384;
  size_t msg_cap = (size_t)c->sizes.cbHeader + max_msg + (size_t)c->sizes.cbTrailer;
  uint8_t *msg = (uint8_t *)malloc(msg_cap);
  if (!msg) {
    set_err(err_buf, err_cap, "out of memory");
    return -1;
  }

  int32_t off = 0;
  while (off < len) {
    size_t chunk = (size_t)(len - off);
    if (chunk > max_msg) {
      chunk = max_msg;
    }
    memcpy(msg + c->sizes.cbHeader, data + off, chunk);

    SecBuffer bufs[4];
    bufs[0].pvBuffer = msg;
    bufs[0].cbBuffer = c->sizes.cbHeader;
    bufs[0].BufferType = SECBUFFER_STREAM_HEADER;
    bufs[1].pvBuffer = msg + c->sizes.cbHeader;
    bufs[1].cbBuffer = (unsigned long)chunk;
    bufs[1].BufferType = SECBUFFER_DATA;
    bufs[2].pvBuffer = msg + c->sizes.cbHeader + chunk;
    bufs[2].cbBuffer = c->sizes.cbTrailer;
    bufs[2].BufferType = SECBUFFER_STREAM_TRAILER;
    bufs[3].pvBuffer = NULL;
    bufs[3].cbBuffer = 0;
    bufs[3].BufferType = SECBUFFER_EMPTY;

    SecBufferDesc desc;
    desc.ulVersion = SECBUFFER_VERSION;
    desc.cBuffers = 4;
    desc.pBuffers = bufs;

    SECURITY_STATUS ss = EncryptMessage(&c->ctxt, 0, &desc, 0);
    if (ss != SEC_E_OK) {
      free(msg);
      set_err(err_buf, err_cap, "EncryptMessage failed (0x%08lx)", (unsigned long)ss);
      return -1;
    }
    size_t total_out = (size_t)bufs[0].cbBuffer + (size_t)bufs[1].cbBuffer + (size_t)bufs[2].cbBuffer;
    int werr = 0;
    int sr = win_send_all_timed(c, msg, total_out, deadline, c->cancel_write ? 2 : 0, &werr);
    if (sr != 0) {
      free(msg);
      if (sr == -2) {
        set_err(err_buf, err_cap, "TLS write timed out");
      } else {
        win_io_error(c, werr);
        set_err(err_buf, err_cap, "TLS write send failed (WSA %d)", werr);
      }
      return -1;
    }
    off += (int32_t)chunk;
  }
  free(msg);
  return off;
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
  PionWinConn *c = (PionWinConn *)h;
  if (c) {
    c->last_io_kind = 0;
    c->last_io_code = 0;
  }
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
  if (c->dec_len == c->dec_off) {
    if (c->io_err) {
      set_err(err_buf, err_cap, "TLS read: previous transport error");
      return -1;
    }
    if (c->eof) {
      return 0;
    }
  }
  if (InterlockedExchange(&c->wake_pending, 0) != 0) {
    if (c->wake_ev != WSA_INVALID_EVENT) {
      WSAResetEvent(c->wake_ev);
    }
    return -3;
  }
  int32_t eff = (timeout_ms > 0) ? timeout_ms : ((timeout_ms == 0) ? c->read_timeout_ms : 0);
  ULONGLONG deadline = eff > 0 ? GetTickCount64() + (ULONGLONG)eff : 0;

  for (;;) {
    size_t avail = c->dec_len - c->dec_off;
    if (avail > 0) {
      size_t take = (avail < (size_t)max_bytes) ? avail : (size_t)max_bytes;
      memcpy(buf, c->dec_buf + c->dec_off, take);
      c->dec_off += take;
      if (c->dec_off == c->dec_len) {
        c->dec_off = c->dec_len = 0;
      }
      return (int32_t)take;
    }
    if (c->io_err) {
      set_err(err_buf, err_cap, "TLS read: previous transport error");
      return -1;
    }
    if (c->eof) {
      return 0;
    }
    if (c->in_renegotiate) {
      int rr = win_resume_renegotiate(c, deadline, 1, err_buf, err_cap);
      if (rr == -2 || rr == -3) {
        return rr;
      }
      if (rr != 0) {
        return -1;
      }
      continue;
    }

    if (c->enc_len > 0) {
      SecBuffer bufs[4];
      bufs[0].pvBuffer = c->enc_buf;
      bufs[0].cbBuffer = (unsigned long)c->enc_len;
      bufs[0].BufferType = SECBUFFER_DATA;
      bufs[1].pvBuffer = NULL; bufs[1].cbBuffer = 0; bufs[1].BufferType = SECBUFFER_EMPTY;
      bufs[2].pvBuffer = NULL; bufs[2].cbBuffer = 0; bufs[2].BufferType = SECBUFFER_EMPTY;
      bufs[3].pvBuffer = NULL; bufs[3].cbBuffer = 0; bufs[3].BufferType = SECBUFFER_EMPTY;
      SecBufferDesc desc;
      desc.ulVersion = SECBUFFER_VERSION;
      desc.cBuffers = 4;
      desc.pBuffers = bufs;

      SECURITY_STATUS ss = DecryptMessage(&c->ctxt, &desc, 0, NULL);
      if (ss == SEC_E_OK || ss == SEC_I_CONTEXT_EXPIRED) {
        /* The peer's close_notify carries no data. The input is then left as it
         * was, still marked SECBUFFER_DATA: it is the alert's own record. */
        int ended = ss == SEC_I_CONTEXT_EXPIRED;
        SecBuffer *data_b = NULL;
        SecBuffer *extra_b = NULL;
        for (int i = 0; i < 4; i++) {
          if (bufs[i].BufferType == SECBUFFER_DATA && !ended) data_b = &bufs[i];
          if (bufs[i].BufferType == SECBUFFER_EXTRA) extra_b = &bufs[i];
        }
        if (data_b && data_b->cbBuffer > 0) {
          if (!append_dec(c, (const uint8_t *)data_b->pvBuffer, (size_t)data_b->cbBuffer)) {
            c->io_err = 1;
            set_err(err_buf, err_cap, "out of memory");
            return -1;
          }
        }
        if (extra_b && extra_b->cbBuffer > 0) {
          memmove(c->enc_buf, extra_b->pvBuffer, (size_t)extra_b->cbBuffer);
          c->enc_len = (size_t)extra_b->cbBuffer;
        } else {
          c->enc_len = 0;
        }
        if (ended) {
          c->eof = 1;
        }
        continue;
      }
      if (ss == SEC_I_RENEGOTIATE) {
        SecBuffer *extra_b = NULL;
        for (int i = 0; i < 4; i++) {
          if (bufs[i].BufferType == SECBUFFER_EXTRA) {
            extra_b = &bufs[i];
            break;
          }
        }
        if (extra_b && extra_b->cbBuffer > 0) {
          memmove(c->enc_buf, extra_b->pvBuffer, (size_t)extra_b->cbBuffer);
          c->enc_len = (size_t)extra_b->cbBuffer;
        } else {
          c->enc_len = 0;
        }
        c->in_renegotiate = 1;
        c->reneg_ss = SEC_I_CONTINUE_NEEDED;
        continue;
      }
      if (ss != SEC_E_INCOMPLETE_MESSAGE) {
        c->io_err = 1;
        set_err(err_buf, err_cap, "DecryptMessage failed (0x%08lx)", (unsigned long)ss);
        return -1;
      }
    }

    if (!ensure_enc_cap(c, c->enc_len + 16384)) {
      c->io_err = 1;
      set_err(err_buf, err_cap, "out of memory");
      return -1;
    }
    int werr = 0;
    int n = win_recv_timed(
        c, (char *)(c->enc_buf + c->enc_len), (int)(c->enc_cap - c->enc_len), deadline, 1, &werr);
    if (n == -2 || n == -3) {
      return n;
    }
    if (n == 0) {
      c->io_err = 1;
      c->last_io_kind = PION_IOERR_UNEXPECTED_EOF;
      set_err(err_buf, err_cap, "TLS read: unexpected EOF (connection closed without close_notify)");
      return -1;
    }
    if (n < 0) {
      c->io_err = 1;
      win_io_error(c, werr);
      set_err(err_buf, err_cap, "TLS read recv failed (WSA %d)", werr);
      return -1;
    }
    c->enc_len += (size_t)n;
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
  PionWinConn *c = (PionWinConn *)h;
  if (c->wake_ev == WSA_INVALID_EVENT) {
    return -1;
  }
  InterlockedExchange(&c->wake_pending, 1);
  return WSASetEvent(c->wake_ev) ? 0 : -1;
}

int64_t pion_tls_wake_token_of(void *h) {
  return h ? ((PionWinConn *)h)->wake_token : 0;
}

int32_t pion_tls_wake_token(int64_t token) {
  return pion_tls_wake_reg_signal(token);
}

void pion_tls_close(void *h) {
  if (!h) {
    return;
  }
  PionWinConn *c = (PionWinConn *)h;
  if (c->wake_token != 0) {
    pion_tls_wake_reg_remove(c->wake_token);
    c->wake_token = 0;
  }
  ULONGLONG linger_until = GetTickCount64() + 500ULL;
  int linger = c->owns_sock && c->sock != INVALID_SOCKET && !c->io_err && !c->io_cancelled && win_linger_needed(c->sock);
  if (!c->io_cancelled && c->has_ctxt && c->sock != INVALID_SOCKET) {
    DWORD shutdown_type = SCHANNEL_SHUTDOWN;
    SecBuffer sb;
    sb.pvBuffer = &shutdown_type;
    sb.cbBuffer = sizeof(shutdown_type);
    sb.BufferType = SECBUFFER_TOKEN;
    SecBufferDesc sbd;
    sbd.ulVersion = SECBUFFER_VERSION;
    sbd.cBuffers = 1;
    sbd.pBuffers = &sb;
    if (ApplyControlToken(&c->ctxt, &sbd) == SEC_E_OK) {
      SecBuffer out_b;
      out_b.pvBuffer = NULL;
      out_b.cbBuffer = 0;
      out_b.BufferType = SECBUFFER_TOKEN;
      SecBufferDesc out_d;
      out_d.ulVersion = SECBUFFER_VERSION;
      out_d.cBuffers = 1;
      out_d.pBuffers = &out_b;
      ULONG out_flags = 0;
      ULONG req_flags = ISC_REQ_SEQUENCE_DETECT | ISC_REQ_REPLAY_DETECT |
                        ISC_REQ_CONFIDENTIALITY | ISC_REQ_ALLOCATE_MEMORY | ISC_REQ_STREAM;
      SECURITY_STATUS sh_ss = InitializeSecurityContextW(
          &c->cred, &c->ctxt, NULL, req_flags, 0, 0, NULL, 0, &c->ctxt, &out_d, &out_flags, NULL);
      if ((sh_ss == SEC_E_OK || sh_ss == SEC_I_CONTEXT_EXPIRED) && out_b.pvBuffer && out_b.cbBuffer > 0) {
        (void)win_send_all_timed(
            c, (const uint8_t *)out_b.pvBuffer, (size_t)out_b.cbBuffer, linger_until, 0, NULL);
      }
      if (out_b.pvBuffer) {
        FreeContextBuffer(out_b.pvBuffer);
      }
    }
  }
  if (linger) {
    win_linger(c->sock, linger_until);
  }
  free_win_conn(c);
}

int64_t pion_tls_listen_ex(
    const char *host,
    int32_t port,
    const char *cert_pem,
    const char *key_pem,
    const char *alpn_csv,
    int32_t *out_fd,
    int32_t *out_port,
    char *err_buf,
    int32_t err_cap) {
  (void)host;
  (void)port;
  (void)cert_pem;
  (void)key_pem;
  (void)alpn_csv;
  if (out_fd) *out_fd = -1;
  if (out_port) *out_port = 0;
  set_err(err_buf, err_cap, "TLS server (tls_listen) is not supported on Windows Schannel yet");
  return 0;
}

int64_t pion_tls_listen(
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
    int64_t id,
    int32_t *out_fd,
    char *sni_buf,
    int32_t sni_cap,
    char *err_buf,
    int32_t err_cap) {
  (void)id;
  if (out_fd) *out_fd = -1;
  if (sni_buf && sni_cap > 0) sni_buf[0] = '\0';
  set_err(err_buf, err_cap, "accept: TLS server is not supported on Windows Schannel yet");
  return NULL;
}

void pion_tls_listener_close(int64_t id) {
  (void)id;
}

void pion_tls_android_set_vm(void *vm) {
  (void)vm;
}
