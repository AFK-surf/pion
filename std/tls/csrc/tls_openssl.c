/* dl_iterate_phdr (link.h) is a GNU / BSD extension, also in musl. */
#define _GNU_SOURCE

#include "tls_abi.h"
#include "tls_linger.h"
#include "tls_wake_reg.h"
#include "tls_listener_reg.h"
#include "pion_ioerr.h"

#include <arpa/inet.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <link.h>
#include <netdb.h>
#include <netinet/in.h>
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

/* ---- System OpenSSL, loaded at run time ----------------------------------
 *
 * This file includes no OpenSSL header and the program links no OpenSSL
 * library: building it needs neither, and its NEEDED entries stay glibc's own.
 * The first call that needs TLS dlopen()s the newest system libssl among
 * PION_OSSL_SONAMES and resolves the functions below from that one handle;
 * dlsym on a handle searches that object's dependency tree, so the libcrypto
 * functions come from the libcrypto of the same generation that libssl itself
 * links (never a mix of 1.1 and 3).
 *
 * Every prototype, typedef and constant below was checked against the
 * official headers of OpenSSL 1.1.1w, 3.0.0, 3.5.10, 4.0.0 and 4.1.1
 * (include/openssl/{ssl,tls1,ssl3,prov_ssl,x509_vfy,x509,err,crypto}.h[.in]):
 * the types are compatible in all five (only parameter names and a top-level
 * `const` on a by-value parameter differ) and the constants are equal, so
 * nothing here branches on the version. Only opaque
 * pointers cross the boundary: no structure is passed by value or has its
 * fields read, no header inline function or variadic function is used. A
 * declaration that disagrees with the real library is memory corruption the
 * compiler cannot see: change one only against those headers. */
typedef struct ssl_st SSL;
typedef struct ssl_ctx_st SSL_CTX;
typedef struct ssl_method_st SSL_METHOD;
typedef struct ssl_cipher_st SSL_CIPHER;
typedef struct X509_VERIFY_PARAM_st X509_VERIFY_PARAM;
typedef struct x509_store_ctx_st X509_STORE_CTX;
/* ssl.h: typedef int (*SSL_verify_cb)(int preverify_ok, X509_STORE_CTX *x509_ctx); */
typedef int (*SSL_verify_cb)(int preverify_ok, X509_STORE_CTX *x509_ctx);
/* ssl.h: typedef int (*SSL_CTX_alpn_select_cb_func)(SSL *ssl, const unsigned char **out,
 * unsigned char *outlen, const unsigned char *in, unsigned int inlen, void *arg); */
typedef int (*SSL_CTX_alpn_select_cb_func)(
    SSL *ssl,
    const unsigned char **out,
    unsigned char *outlen,
    const unsigned char *in,
    unsigned int inlen,
    void *arg);

/* Constants, identical in 1.1.1 / 3.x / 4.x. */
#define SSL_ERROR_SSL 1                    /* ssl.h */
#define SSL_ERROR_WANT_READ 2              /* ssl.h */
#define SSL_ERROR_WANT_WRITE 3             /* ssl.h */
#define SSL_ERROR_SYSCALL 5                /* ssl.h */
#define SSL_ERROR_ZERO_RETURN 6            /* ssl.h */
#define SSL_VERIFY_NONE 0x00               /* ssl.h */
#define SSL_VERIFY_PEER 0x01               /* ssl.h */
#define SSL_FILETYPE_PEM 1                 /* ssl.h: X509_FILETYPE_PEM (x509.h) */
#define SSL_TLSEXT_ERR_OK 0                /* tls1.h */
#define SSL_TLSEXT_ERR_NOACK 3             /* tls1.h */
#define OPENSSL_NPN_NEGOTIATED 1           /* ssl.h */
#define SSL_CTRL_SET_TLSEXT_HOSTNAME 55    /* ssl.h */
#define SSL_CTRL_SET_MIN_PROTO_VERSION 123 /* ssl.h */
#define TLSEXT_NAMETYPE_host_name 0        /* tls1.h */
#define TLS1_2_VERSION 0x0303              /* prov_ssl.h (3.x / 4.x), tls1.h (1.1.1) */
#define X509_V_OK 0                        /* x509_vfy.h */
#define OPENSSL_VERSION 0                  /* crypto.h */

/* Oldest accepted library: 1.1.1 (TLS 1.3, and the oldest release checked
 * above). OpenSSL_version_num() is 0xMNN00PP0 from 3.0 on and 0xMNNFFPPS
 * before; both order correctly against this. */
#define PION_OSSL_MIN_VERSION 0x10101000UL

/* Newest generation first. Only bare sonames: the dynamic loader searches its
 * usual places (LD_LIBRARY_PATH unless AT_SECURE, ld.so.cache, default
 * directories), exactly what it searched when the program linked libssl
 * directly. libssl.so.4: OpenSSL 4.x; libssl.so.3: 3.x (Debian 12+, Ubuntu
 * 22.04+, RHEL 9+, Fedora, Arch, Amazon Linux 2023); libssl.so.1.1: 1.1.1
 * (Debian 10/11, Ubuntu 18.04/20.04, RHEL 8, SLES 15 up to SP5). Not probed:
 * the unversioned libssl.so (a -dev symlink to one of these), 1.0.x and
 * LibreSSL sonames. */
static const char *const PION_OSSL_SONAMES[] = {"libssl.so.4", "libssl.so.3", "libssl.so.1.1"};

/* X(return type, name, parameter list): every function this file calls. */
#define PION_OSSL_FUNCS(X)                                                                      \
  X(unsigned long, OpenSSL_version_num, (void))                                                 \
  X(const char *, OpenSSL_version, (int type))                                                  \
  X(const SSL_METHOD *, TLS_client_method, (void))                                              \
  X(const SSL_METHOD *, TLS_server_method, (void))                                              \
  X(SSL_CTX *, SSL_CTX_new, (const SSL_METHOD *meth))                                           \
  X(void, SSL_CTX_free, (SSL_CTX *ctx))                                                         \
  X(long, SSL_CTX_ctrl, (SSL_CTX *ctx, int cmd, long larg, void *parg))                         \
  X(int, SSL_CTX_set_default_verify_paths, (SSL_CTX *ctx))                                      \
  X(void, SSL_CTX_set_verify, (SSL_CTX *ctx, int mode, SSL_verify_cb callback))                 \
  X(int, SSL_CTX_use_certificate_chain_file, (SSL_CTX *ctx, const char *file))                  \
  X(int, SSL_CTX_use_PrivateKey_file, (SSL_CTX *ctx, const char *file, int type))               \
  X(int, SSL_CTX_check_private_key, (const SSL_CTX *ctx))                                       \
  X(void, SSL_CTX_set_alpn_select_cb, (SSL_CTX *ctx, SSL_CTX_alpn_select_cb_func cb, void *arg)) \
  X(SSL *, SSL_new, (SSL_CTX *ctx))                                                             \
  X(void, SSL_free, (SSL *ssl))                                                                 \
  X(long, SSL_ctrl, (SSL *ssl, int cmd, long larg, void *parg))                                 \
  X(int, SSL_set_fd, (SSL *s, int fd))                                                          \
  X(X509_VERIFY_PARAM *, SSL_get0_param, (SSL *ssl))                                            \
  X(int, SSL_set_alpn_protos, (SSL *ssl, const unsigned char *protos, unsigned int protos_len)) \
  X(int, SSL_connect, (SSL *ssl))                                                               \
  X(int, SSL_accept, (SSL *ssl))                                                                \
  X(int, SSL_get_error, (const SSL *s, int ret_code))                                           \
  X(long, SSL_get_verify_result, (const SSL *ssl))                                              \
  X(const char *, SSL_get_version, (const SSL *s))                                              \
  X(const SSL_CIPHER *, SSL_get_current_cipher, (const SSL *s))                                 \
  X(const char *, SSL_CIPHER_get_name, (const SSL_CIPHER *c))                                   \
  X(const char *, SSL_get_servername, (const SSL *s, int type))                                 \
  X(void, SSL_get0_alpn_selected, (const SSL *ssl, const unsigned char **data, unsigned int *len)) \
  X(int, SSL_write, (SSL *ssl, const void *buf, int num))                                       \
  X(int, SSL_read, (SSL *ssl, void *buf, int num))                                              \
  X(int, SSL_shutdown, (SSL *s))                                                                \
  X(int,                                                                                        \
    SSL_select_next_proto,                                                                      \
    (unsigned char **out,                                                                       \
     unsigned char *outlen,                                                                     \
     const unsigned char *server,                                                               \
     unsigned int server_len,                                                                   \
     const unsigned char *client,                                                               \
     unsigned int client_len))                                                                  \
  X(unsigned long, ERR_get_error, (void))                                                       \
  X(void, ERR_error_string_n, (unsigned long e, char *buf, size_t len))                         \
  X(int, X509_VERIFY_PARAM_set1_host, (X509_VERIFY_PARAM *param, const char *name, size_t namelen)) \
  X(int, X509_VERIFY_PARAM_set1_ip_asc, (X509_VERIFY_PARAM *param, const char *ipasc))          \
  X(const char *, X509_verify_cert_error_string, (long n))

typedef struct {
#define PION_OSSL_FIELD(ret, name, params) ret(*name) params;
  PION_OSSL_FUNCS(PION_OSSL_FIELD)
#undef PION_OSSL_FIELD
} PionOssl;

static PionOssl g_ossl;
#define PION_OSSL_ONE(ret, name, params) +1
_Static_assert(
    sizeof(PionOssl) == (0 PION_OSSL_FUNCS(PION_OSSL_ONE)) * sizeof(void *),
    "PionOssl must be exactly one pointer per PION_OSSL_FUNCS entry");
#undef PION_OSSL_ONE
/* Set once by ossl_load_once (under pthread_once) and only read afterwards. */
static int g_ossl_ok;
static char g_ossl_err[1024];
static char g_ossl_version[1100];
static pthread_once_t g_ossl_once = PTHREAD_ONCE_INIT;

/* A statically linked executable (glibc or musl, `-static` or `-static-pie`)
 * has no ELF interpreter (PT_INTERP): no dynamic loader runs it, and dlopen
 * cannot work there (musl's always fails, glibc's is unsupported for this). A
 * static PIE does have a dynamic section, so that is not the test.
 * dl_iterate_phdr reports the main program first, in static programs too. */
static int ossl_main_has_interp_cb(struct dl_phdr_info *info, size_t size, void *data) {
  (void)size;
  int *has_interp = (int *)data;
  for (ElfW(Half) i = 0; i < info->dlpi_phnum; i++) {
    if (info->dlpi_phdr[i].p_type == PT_INTERP) {
      *has_interp = 1;
    }
  }
  return 1; /* the main program only */
}

static int ossl_is_static_program(void) {
  int has_interp = 0;
  dl_iterate_phdr(ossl_main_has_interp_cb, &has_interp);
  return !has_interp;
}

static void ossl_appendf(char *buf, size_t cap, size_t *pos, const char *fmt, ...) {
  if (*pos + 1 >= cap) {
    return;
  }
  va_list ap;
  va_start(ap, fmt);
  int n = vsnprintf(buf + *pos, cap - *pos, fmt, ap);
  va_end(ap);
  if (n < 0) {
    return;
  }
  *pos = ((size_t)n >= cap - *pos) ? cap - 1 : *pos + (size_t)n;
}

/* The names of PION_OSSL_FUNCS, in order, as one NUL-separated string. */
static const char PION_OSSL_NAMES[] =
#define PION_OSSL_NAME(ret, name, params) #name "\0"
    PION_OSSL_FUNCS(PION_OSSL_NAME)
#undef PION_OSSL_NAME
    ;

/* Resolves every function from h into api, slot by slot (PionOssl is nothing
 * but function pointers, one per name, in the same order; POSIX dlsym hands
 * out function addresses as void *). Returns the first missing name. */
static const char *ossl_resolve(void *h, PionOssl *api) {
  char *slot = (char *)api;
  for (const char *name = PION_OSSL_NAMES; *name; name += strlen(name) + 1) {
    void *p = dlsym(h, name);
    if (!p) {
      return name;
    }
    memcpy(slot, &p, sizeof(p));
    slot += sizeof(p);
  }
  return NULL;
}

static void ossl_load_once(void) {
  size_t pos = 0;
  int is_static = ossl_is_static_program();
  char tried[768];
  size_t tpos = 0;
  tried[0] = '\0';
  for (size_t i = 0; !is_static && i < sizeof(PION_OSSL_SONAMES) / sizeof(PION_OSSL_SONAMES[0]); i++) {
    const char *so = PION_OSSL_SONAMES[i];
    if (tpos > 0) {
      ossl_appendf(tried, sizeof(tried), &tpos, "; ");
    }
    /* RTLD_LOCAL: the symbols of the libraries this loads are not made
     * available to resolve other objects' references (another OpenSSL the
     * program links keeps its own bindings). RTLD_NOW: every reference inside
     * libssl / libcrypto is bound here, so a damaged candidate fails this
     * dlopen and the next candidate is tried, instead of failing in the
     * middle of a handshake. A handle is never
     * dlclose()d, not even a rejected one: once initialised, OpenSSL has
     * registered exit handlers and thread-local destructors that unloading
     * would leave dangling. */
    void *h = dlopen(so, RTLD_NOW | RTLD_LOCAL);
    if (!h) {
      const char *e = dlerror();
      if (e && strstr(e, "Dynamic loading not supported")) {
        is_static = 1; /* belt and braces: musl reports a static program so */
        break;
      }
      ossl_appendf(tried, sizeof(tried), &tpos, "%s: %s", so, e ? e : "not found");
      continue;
    }
    PionOssl api;
    memset(&api, 0, sizeof(api));
    const char *missing = ossl_resolve(h, &api);
    if (missing) {
      ossl_appendf(tried, sizeof(tried), &tpos, "%s: missing symbol %s", so, missing);
      continue;
    }
    unsigned long v = api.OpenSSL_version_num();
    if (v < PION_OSSL_MIN_VERSION) {
      ossl_appendf(
          tried,
          sizeof(tried),
          &tpos,
          "%s: version 0x%08lx is older than the required 1.1.1 (0x%08lx)",
          so,
          v,
          (unsigned long)PION_OSSL_MIN_VERSION);
      continue;
    }
    g_ossl = api;
    g_ossl_ok = 1;
    return;
  }
  if (is_static) {
    ossl_appendf(
        g_ossl_err,
        sizeof(g_ossl_err),
        &pos,
        "this program is statically linked and cannot load the system OpenSSL (libssl); "
        "build a dynamically linked glibc program to use TLS on Linux");
  } else {
    ossl_appendf(
        g_ossl_err,
        sizeof(g_ossl_err),
        &pos,
        "no usable system OpenSSL 1.1.1 or newer (install it, e.g. Debian/Ubuntu libssl3, "
        "Fedora/RHEL openssl-libs); tried %s",
        tried);
  }
}

static void ossl_fill_unavailable_version(void) {
  snprintf(g_ossl_version, sizeof(g_ossl_version), "OpenSSL (unavailable: %s)", g_ossl_err);
}

static void set_err(char *buf, int32_t cap, const char *fmt, ...);

/* Loads OpenSSL once per process (thread-safe; a failure is cached too).
 * Returns 1 when usable, else 0 with the reason in err_buf. */
static int ossl_ready(char *err_buf, int32_t err_cap) {
  pthread_once(&g_ossl_once, ossl_load_once);
  if (g_ossl_ok) {
    return 1;
  }
  set_err(err_buf, err_cap, "TLS unavailable: %s", g_ossl_err);
  return 0;
}

/* From here on the OpenSSL names call through the loaded table. */
#define PION_OSSL_CALL(name) (*g_ossl.name)
#define OpenSSL_version PION_OSSL_CALL(OpenSSL_version)
#define TLS_client_method PION_OSSL_CALL(TLS_client_method)
#define TLS_server_method PION_OSSL_CALL(TLS_server_method)
#define SSL_CTX_new PION_OSSL_CALL(SSL_CTX_new)
#define SSL_CTX_free PION_OSSL_CALL(SSL_CTX_free)
#define SSL_CTX_ctrl PION_OSSL_CALL(SSL_CTX_ctrl)
#define SSL_CTX_set_default_verify_paths PION_OSSL_CALL(SSL_CTX_set_default_verify_paths)
#define SSL_CTX_set_verify PION_OSSL_CALL(SSL_CTX_set_verify)
#define SSL_CTX_use_certificate_chain_file PION_OSSL_CALL(SSL_CTX_use_certificate_chain_file)
#define SSL_CTX_use_PrivateKey_file PION_OSSL_CALL(SSL_CTX_use_PrivateKey_file)
#define SSL_CTX_check_private_key PION_OSSL_CALL(SSL_CTX_check_private_key)
#define SSL_CTX_set_alpn_select_cb PION_OSSL_CALL(SSL_CTX_set_alpn_select_cb)
#define SSL_new PION_OSSL_CALL(SSL_new)
#define SSL_free PION_OSSL_CALL(SSL_free)
#define SSL_ctrl PION_OSSL_CALL(SSL_ctrl)
#define SSL_set_fd PION_OSSL_CALL(SSL_set_fd)
#define SSL_get0_param PION_OSSL_CALL(SSL_get0_param)
#define SSL_set_alpn_protos PION_OSSL_CALL(SSL_set_alpn_protos)
#define SSL_connect PION_OSSL_CALL(SSL_connect)
#define SSL_accept PION_OSSL_CALL(SSL_accept)
#define SSL_get_error PION_OSSL_CALL(SSL_get_error)
#define SSL_get_verify_result PION_OSSL_CALL(SSL_get_verify_result)
#define SSL_get_version PION_OSSL_CALL(SSL_get_version)
#define SSL_get_current_cipher PION_OSSL_CALL(SSL_get_current_cipher)
#define SSL_CIPHER_get_name PION_OSSL_CALL(SSL_CIPHER_get_name)
#define SSL_get_servername PION_OSSL_CALL(SSL_get_servername)
#define SSL_get0_alpn_selected PION_OSSL_CALL(SSL_get0_alpn_selected)
#define SSL_write PION_OSSL_CALL(SSL_write)
#define SSL_read PION_OSSL_CALL(SSL_read)
#define SSL_shutdown PION_OSSL_CALL(SSL_shutdown)
#define SSL_select_next_proto PION_OSSL_CALL(SSL_select_next_proto)
#define ERR_get_error PION_OSSL_CALL(ERR_get_error)
#define ERR_error_string_n PION_OSSL_CALL(ERR_error_string_n)
#define X509_VERIFY_PARAM_set1_host PION_OSSL_CALL(X509_VERIFY_PARAM_set1_host)
#define X509_VERIFY_PARAM_set1_ip_asc PION_OSSL_CALL(X509_VERIFY_PARAM_set1_ip_asc)
#define X509_verify_cert_error_string PION_OSSL_CALL(X509_verify_cert_error_string)
/* Header macros (identical in 1.1.1 / 3.x / 4.x). */
#define SSL_CTX_set_min_proto_version(ctx, version) \
  SSL_CTX_ctrl(ctx, SSL_CTRL_SET_MIN_PROTO_VERSION, version, NULL)
#define SSL_set_tlsext_host_name(s, name) \
  SSL_ctrl(s, SSL_CTRL_SET_TLSEXT_HOSTNAME, TLSEXT_NAMETYPE_host_name, (void *)(name))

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
  int client;
  int eof;
  int io_err;
  int32_t last_io_kind;
  int32_t last_io_code;
  int32_t read_timeout_ms;
  int32_t write_timeout_ms;
} PionTlsConn;

typedef struct {
  PionTlsListenerRef ref; /* first: see tls_listener_reg.h */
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

/* A host with `:` must be an IPv6 address inet_pton accepts. std/tls checks
 * this before calling the backend; refusing here as well keeps a scoped or
 * bracketed string (which getaddrinfo may resolve) from falling through to
 * the DNS-name / SNI branch. */
static int bad_colon_host(const char *host, char *err_buf, int32_t err_cap) {
  if (!host || !strchr(host, ':') || is_ip_literal(host)) {
    return 0;
  }
  set_err(err_buf, err_cap, "unsupported IPv6 host `%s`: give the bare address (no brackets, zone id or port)", host);
  return 1;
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
  if (!ossl_ready(NULL, 0)) {
    /* Written once, under g_ossl_once's happens-before, by the first caller
     * that gets here; later callers read the same bytes. */
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    pthread_once(&once, ossl_fill_unavailable_version);
    return g_ossl_version;
  }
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
  /* Fail closed: verification needs the name to verify the peer against;
   * without one the host check below would be skipped and any certificate a
   * trusted CA issued accepted. (Pion checks first; this holds whoever the
   * caller.) Before the fd is touched. */
  if (verify_cert && !(host && host[0])) {
    set_err(err_buf, err_cap, "empty host name: verifying the peer needs the name it should have");
    return NULL;
  }
  if (bad_colon_host(host, err_buf, err_cap)) {
    return NULL;
  }
  if (!ossl_ready(err_buf, err_cap)) {
    return NULL;
  }
  /* Only once TLS is usable: a program that falls back to plain I/O when TLS
   * is unavailable keeps its own SIGPIPE disposition. */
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
  if (ok && verify_cert) {
    if (ip) {
      ok = (X509_VERIFY_PARAM_set1_ip_asc(SSL_get0_param(ssl), host) == 1);
    } else {
      /* The identity type is ours to decide: inet_pton said this is not an
       * IP address, so it is verified as a DNS name through the DNS-only
       * interface. SSL_set1_host is never used: 3.x / 4.x let it guess
       * (through OpenSSL's own IPv4 parser, which differs between versions)
       * and it is deprecated in 4.0. run_loader_e2e.sh checks that the
       * binary references neither SSL_set1_host nor SSL_add1_host. */
      ok = (X509_VERIFY_PARAM_set1_host(SSL_get0_param(ssl), host, 0) == 1);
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
  c->client = 1;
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

  if (bad_colon_host(host, err_buf, err_cap)) {
    return NULL;
  }
  /* Before any name lookup or socket: a host without a usable OpenSSL fails
   * here and leaves no file descriptor behind. */
  if (!ossl_ready(err_buf, err_cap)) {
    return NULL;
  }
  pthread_once(&g_sigpipe_once, ignore_sigpipe);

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
  int64_t deadline = timeout_ms > 0 ? now_ms() + timeout_ms : 0;
  return openssl_client_handshake(
      (int)fd, host ? host : "", port > 0 ? port : -1, verify_cert, deadline, alpn_csv, err_buf, err_cap);
}

#include "tls_cancel.h"

static void tls_cancel_socket(void *target) {
  int fd = *(int *)target;
  (void)shutdown(fd, SHUT_RDWR);
}

int32_t pion_tls_cancel_write_start(int64_t token, void *h) {
  return h && tls_cancel_attach((void *)(intptr_t)token, tls_cancel_socket, &((PionTlsConn *)h)->fd);
}

void *pion_tls_wrap_fd_cancel(
    int32_t fd, const char *host, int32_t port, int32_t verify_cert, int32_t timeout_ms,
    const char *alpn_csv, char *err_buf, int32_t err_cap, int64_t token) {
  if (err_buf && err_cap > 0) err_buf[0] = '\0';
  if (fd < 0) {
    set_err(err_buf, err_cap, "invalid socket descriptor");
    return NULL;
  }
  int target = (int)fd;
  if (!tls_cancel_attach((void *)(intptr_t)token, tls_cancel_socket, &target)) {
    set_err(err_buf, err_cap, "TLS handshake cancelled");
    return NULL;
  }
  void *h = pion_tls_wrap_fd_ex(fd, host, port, verify_cert, timeout_ms, alpn_csv, err_buf, err_cap);
  /* The caller owns fd on failure and h on success. Unbind before either
   * can be closed. The owner makes the final cancellation check. */
  pion_tls_cancel_finish(token);
  return h;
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
  return ossl_ready(err_buf, err_cap) ? 0 : -1;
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

static void openssl_io_errno(PionTlsConn *c, int code) {
  int32_t kind = pion_ioerr_kind_from_errno(code);
  if (kind > 0) {
    c->last_io_kind = kind;
    c->last_io_code = code;
  }
}

static void openssl_io_error(
    PionTlsConn *c, int n, int ssl_err, int saved_errno, const char *errs) {
  if (ssl_err == SSL_ERROR_SYSCALL && saved_errno != 0) {
    openssl_io_errno(c, saved_errno);
  } else if ((n == 0 && ssl_err == SSL_ERROR_SYSCALL && !errs[0]) ||
             (ssl_err == SSL_ERROR_SSL && strstr(errs, "unexpected eof while reading"))) {
    c->last_io_kind = PION_IOERR_UNEXPECTED_EOF;
  }
}

int32_t pion_tls_last_io_error(void *h, int32_t *out_code) {
  PionTlsConn *c = (PionTlsConn *)h;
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
  PionTlsConn *c = (PionTlsConn *)h;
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
  pthread_once(&g_sigpipe_once, ignore_sigpipe);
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
#ifdef PION_TLS_TEST_WRITE_WAIT
    extern void pion_tls_e2e_note_write_wait(void);
    pion_tls_e2e_note_write_wait();
#endif
      int pr = wait_fd_deadline(
          c->fd, ssl_err == SSL_ERROR_WANT_WRITE ? POLLOUT : POLLIN, deadline);
      if (pr == 0) {
        set_err(err_buf, err_cap, "TLS write timed out");
        return -1;
      }
      if (pr < 0) {
        int code = errno;
        if (code != 0) openssl_io_errno(c, code);
        set_err(err_buf, err_cap, "TLS write poll failed: %s", strerror(code));
        return -1;
      }
      continue;
    }
    char errs[256];
    drain_openssl_errors(errs, sizeof(errs));
    openssl_io_error(c, rc, ssl_err, saved_errno, errs);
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
  PionTlsConn *c = (PionTlsConn *)h;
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
        int code = errno;
        if (code != 0) openssl_io_errno(c, code);
        set_err(err_buf, err_cap, "TLS read poll failed: %s", strerror(code));
        return -1;
      }
      continue;
    }
    char errs[256];
    drain_openssl_errors(errs, sizeof(errs));
    openssl_io_error(c, n, ssl_err, saved_errno, errs);
    c->io_err = 1;
    if (n == 0 && ssl_err == SSL_ERROR_SYSCALL && saved_errno == 0 && !errs[0]) {
      /* OpenSSL 1.1.1 reports a TCP close without close_notify this way (3.x
       * and 4.x report it as SSL_ERROR_SSL "unexpected eof while reading").
       * It is not a clean end of stream: the peer, or an attacker, may have
       * cut the data short. Same Error as 3.x / 4.x on every version. */
      set_err(err_buf, err_cap, "SSL_read failed: unexpected EOF (connection closed without close_notify)");
      return -1;
    }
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
  int64_t linger_until = pion_linger_now_ms() + PION_TLS_LINGER_MS;
  int linger = c->owns_fd && c->fd >= 0 && !c->io_err && pion_linger_needed(c->fd, c->client);
  if (c->ssl) {
    if (!c->io_err && c->fd >= 0) {
      for (;;) {
        errno = 0;
        int sh_rc = SSL_shutdown(c->ssl);
        if (sh_rc >= 0 || SSL_get_error(c->ssl, sh_rc) != SSL_ERROR_WANT_WRITE) {
          break;
        }
        int pr = 0;
        struct pollfd p = {.fd = c->fd, .events = POLLOUT, .revents = 0};
        for (;;) {
          int64_t left = linger_until - pion_linger_now_ms();
          if (left <= 0) {
            pr = 0;
            break;
          }
          pr = poll(&p, 1, (int)left);
          if (pr < 0 && errno == EINTR) {
            continue;
          }
          break;
        }
        if (pr <= 0 || (p.revents & (POLLERR | POLLHUP | POLLNVAL))) {
          break;
        }
      }
    }
    SSL_free(c->ssl);
  }
  if (linger) {
    pion_linger(c->fd, linger_until);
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
  if (out_fd) {
    *out_fd = -1;
  }
  if (out_port) {
    *out_port = 0;
  }
  if (!ossl_ready(err_buf, err_cap)) {
    return 0;
  }
  pthread_once(&g_sigpipe_once, ignore_sigpipe);
  drain_openssl_errors(NULL, 0);

  uint8_t *alpn_wire = NULL;
  size_t alpn_wire_len = 0;
  if (encode_alpn_wire(alpn_csv, &alpn_wire, &alpn_wire_len, err_buf, err_cap) != 0) {
    return 0;
  }

  SSL_CTX *ctx = SSL_CTX_new(TLS_server_method());
  if (!ctx) {
    char errs[256];
    drain_openssl_errors(errs, sizeof(errs));
    free(alpn_wire);
    set_err(err_buf, err_cap, "SSL_CTX_new failed: %s", errs);
    return 0;
  }
  SSL_CTX_set_min_proto_version(ctx, TLS1_2_VERSION);

  if (SSL_CTX_use_certificate_chain_file(ctx, cert_pem) != 1) {
    char errs[256];
    drain_openssl_errors(errs, sizeof(errs));
    free(alpn_wire);
    set_err(err_buf, err_cap, "loading certificate chain `%s` failed: %s", cert_pem, errs);
    SSL_CTX_free(ctx);
    return 0;
  }
  if (SSL_CTX_use_PrivateKey_file(ctx, key_pem, SSL_FILETYPE_PEM) != 1) {
    char errs[256];
    drain_openssl_errors(errs, sizeof(errs));
    free(alpn_wire);
    set_err(err_buf, err_cap, "loading private key `%s` failed: %s", key_pem, errs);
    SSL_CTX_free(ctx);
    return 0;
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
    return 0;
  }

  int fd = socket(AF_INET, SOCK_STREAM, 0);
  if (fd < 0) {
    free(alpn_wire);
    set_err(err_buf, err_cap, "listen on %s:%d failed: %s", host ? host : "", (int)port, strerror(errno));
    SSL_CTX_free(ctx);
    return 0;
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
    return 0;
  }

  if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0 || listen(fd, 128) != 0) {
    int e = errno;
    close(fd);
    free(alpn_wire);
    SSL_CTX_free(ctx);
    set_err(err_buf, err_cap, "listen on %s:%d failed: %s", host ? host : "", (int)port, strerror(e));
    return 0;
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
    return 0;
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
  return pion_tls_listener_add(&l->ref);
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

/* Waits for `events` on `fd` (none when -1). 1: ready, 0: the time is over, -1:
 * the listener was closed, or an error. `shutdown` on a listening socket ends its
 * wait for connections, and poll reports it as hung up from then on. */
static int wait_fd_or_stop(PionTlsListener *l, int fd, short events, int64_t deadline_ms) {
  for (;;) {
    int64_t left = deadline_ms > 0 ? deadline_ms - now_ms() : -1;
    if (deadline_ms > 0 && left <= 0) {
      return 0;
    }
    struct pollfd p[2] = {{l->fd, 0, 0}, {fd, events, 0}};
    int pr = poll(p, 2, (int)left);
    if (pr < 0 && errno != EINTR) {
      return -1;
    }
    if (pr > 0) {
      return p[0].revents ? -1 : 1;
    }
  }
}

/* Closed, or `l->fd` is no listening socket any more. */
static int listener_stopped(PionTlsListener *l) {
  struct pollfd p = {l->fd, 0, 0};
  return poll(&p, 1, 0) > 0;
}

static void free_listener(PionTlsListener *l) {
  SSL_CTX_free(l->ctx);
  drain_openssl_errors(NULL, 0);
  close(l->fd);
  free(l->alpn_wire);
  free(l);
}

static void *accept_on(
    PionTlsListener *l,
    int32_t *out_fd,
    char *sni_buf,
    int32_t sni_cap,
    char *err_buf,
    int32_t err_cap) {
  int cfd;
  while ((cfd = accept(l->fd, NULL, NULL)) < 0) {
    int e = errno;
    if (listener_stopped(l)) {
      set_err(err_buf, err_cap, "accept on closed listener");
      return NULL;
    }
    if (e != EINTR && e != ECONNABORTED) {
      /* Out of descriptors or memory: the connection stays in the queue, and
       * without a pause this would spin. */
      wait_fd_or_stop(l, -1, 0, now_ms() + 100);
    }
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
  int waited = 1;
  int64_t deadline = now_ms() + PION_TLS_ACCEPT_HANDSHAKE_MS;
  for (;;) {
    errno = 0;
    rc = SSL_accept(ssl);
    if (rc == 1) {
      break;
    }
    int ssl_err = SSL_get_error(ssl, rc);
    if (ssl_err == SSL_ERROR_WANT_READ || ssl_err == SSL_ERROR_WANT_WRITE) {
      waited = wait_fd_or_stop(l, cfd, ssl_err == SSL_ERROR_WANT_WRITE ? POLLOUT : POLLIN, deadline);
      if (waited > 0) {
        continue;
      }
    }
    break;
  }
  if (rc != 1) {
    int ssl_err = SSL_get_error(ssl, rc);
    char errs[256];
    drain_openssl_errors(errs, sizeof(errs));
    SSL_free(ssl);
    close(cfd);
    if (waited <= 0) {
      set_err(err_buf, err_cap, "TLS server handshake %s", waited == 0 ? "timed out" : "failed: listener closed");
      return NULL;
    }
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

void *pion_tls_accept(
    int64_t id,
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
  PionTlsListener *l = (PionTlsListener *)pion_tls_listener_acquire(id, 0);
  if (!l) {
    set_err(err_buf, err_cap, "accept on closed listener");
    return NULL;
  }
  void *c = accept_on(l, out_fd, sni_buf, sni_cap, err_buf, err_cap);
  if (pion_tls_listener_release(&l->ref)) {
    free_listener(l);
  }
  return c;
}

/* Does not wait for the threads in `pion_tls_accept`; the last one to leave frees
 * the listener. Until then its descriptor stays open, so that no other file gets
 * the same number while a thread may still use it. */
void pion_tls_listener_close(int64_t id) {
  PionTlsListener *l = (PionTlsListener *)pion_tls_listener_acquire(id, 1);
  if (!l) {
    return;
  }
  shutdown(l->fd, SHUT_RDWR); /* ends every wait: see wait_fd_or_stop */
  if (pion_tls_listener_release(&l->ref)) {
    free_listener(l);
  }
}

void pion_tls_android_set_vm(void *vm) {
  (void)vm;
}
