#!/bin/sh
# Host-JVM E2E for std/tls/csrc/tls_android.c:
#   Compiles std/tls/csrc/tls_android.c directly against a host JDK (JNI_CreateJavaVM)
#   with -Wall -Wextra -Werror and drives real TLS 1.3 & TLS 1.2 handshakes against
#   a local Python ssl.SSLContext server:
#     1. Pre-JVM registration calls return clean errors without poisoning later init.
#     2. pion_tls_android_set_vm(vm) activates SSLEngine; pion_tls_version() reports provider.
#     3. verify_cert=0 and pion_tls_listen/pion_tls_accept fail closed with unsupported errors.
#     4. Untrusted self-signed cert (no SSL_CERT_FILE) is rejected.
#     5. SSL_CERT_FILE enables verified TLS 1.3 & TLS 1.2 GET + 48 KiB POST /echo round-trips
#        with SNI="localhost", negotiated protocol/cipher inspection, and tls_wrap_fd upgrade.
#     6. Hostname mismatch ("127.0.0.1" vs DNS:localhost cert) is rejected; wrap_fd failure
#        preserves caller's fd.
#     7. A client that writes 1 MiB and closes loses nothing.
#     8. shutdown(fd, SHUT_RDWR) from another thread unblocks a pending pion_tls_read.
#
# Usage: sh std/tls/e2e/run_android_jvm_e2e.sh
set -eu
HERE="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
TLS_DIR="$(CDPATH= cd -- "$HERE/.." && pwd)"
PYTHON="${PYTHON:-python3}"
CC_BIN="${CC:-cc}"

find_jdk() {
  for cand in \
    "${JAVA_HOME:-}" \
    /opt/homebrew/opt/openjdk@17/libexec/openjdk.jdk/Contents/Home \
    /opt/homebrew/opt/openjdk/libexec/openjdk.jdk/Contents/Home \
    /usr/lib/jvm/default-java \
    /usr/lib/jvm/java-21-openjdk-amd64 \
    /usr/lib/jvm/java-17-openjdk-amd64 \
    /usr/lib/jvm/java-21-openjdk-arm64 \
    /usr/lib/jvm/java-17-openjdk-arm64; do
    [ -n "$cand" ] || continue
    if [ -f "$cand/include/jni.h" ] && [ -d "$cand/lib/server" ]; then
      printf '%s\n' "$cand"
      return 0
    fi
  done
  if command -v javac >/dev/null 2>&1; then
    jbin="$(command -v javac)"
    jreal="$(readlink -f "$jbin" 2>/dev/null || "$PYTHON" -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$jbin")"
    jhome="$(dirname "$(dirname "$jreal")")"
    if [ -f "$jhome/include/jni.h" ] && [ -d "$jhome/lib/server" ]; then
      printf '%s\n' "$jhome"
      return 0
    fi
  fi
  return 1
}

JDK_HOME="$(find_jdk || true)"
if [ -z "$JDK_HOME" ]; then
  if [ "${PION_REQUIRE_ANDROID_JVM_E2E:-0}" = "1" ]; then
    echo "FAIL: no JDK with include/jni.h and lib/server found" >&2
    exit 1
  fi
  echo "NOTE: no host JDK found; skipping Android SSLEngine host-JVM E2E"
  exit 0
fi

UNAME_S="$(uname -s)"
case "$UNAME_S" in
  Darwin) JNI_MD="darwin" ;;
  Linux) JNI_MD="linux" ;;
  *) echo "NOTE: unsupported host OS $UNAME_S for host-JVM E2E"; exit 0 ;;
esac

if [ ! -f "$JDK_HOME/include/$JNI_MD/jni_md.h" ]; then
  echo "FAIL: missing $JDK_HOME/include/$JNI_MD/jni_md.h" >&2
  exit 1
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

cat > "$TMP/req.cnf" <<'CNFEOF'
[req]
distinguished_name = dn
x509_extensions = v3_ext
prompt = no

[dn]
CN = localhost

[v3_ext]
subjectAltName = DNS:localhost
extendedKeyUsage = serverAuth
CNFEOF

openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 1 \
  -config "$TMP/req.cnf" \
  -keyout "$TMP/key.pem" -out "$TMP/cert.pem" 2>/dev/null

cat > "$TMP/driver.c" <<'CEOF'
#define _POSIX_C_SOURCE 200809L
#include "tls_abi.h"
#include "pion_ioerr.h"

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <jni.h>
#include <netinet/in.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

static void die(const char *msg) {
  fprintf(stderr, "FAIL: %s\n", msg);
  exit(1);
}

static int tcp_connect_loopback(int port) {
  int fd = socket(AF_INET, SOCK_STREAM, 0);
  if (fd < 0) return -1;
  struct sockaddr_in sa;
  memset(&sa, 0, sizeof sa);
  sa.sin_family = AF_INET;
  sa.sin_port = htons((uint16_t)port);
  inet_pton(AF_INET, "127.0.0.1", &sa.sin_addr);
  if (connect(fd, (struct sockaddr *)&sa, sizeof sa) != 0) {
    close(fd);
    return -1;
  }
  return fd;
}

static void *shutdown_later(void *arg) {
  int fd = *(int *)arg;
  struct timespec ts = {0, 150000000}; /* 150 ms */
  nanosleep(&ts, NULL);
  shutdown(fd, SHUT_RDWR);
  return NULL;
}

static void *wake_later(void *arg) {
  void *h = arg;
  struct timespec ts = {0, 60000000}; /* 60 ms */
  nanosleep(&ts, NULL);
  if (pion_tls_wake(h) != 0) {
    die("pion_tls_wake failed in background thread");
  }
  return NULL;
}

struct WorkerArgs {
  int port;
  int ok;
};

/* External pthread that has never touched JNI before: calls pion_tls_connect /
 * write / read / close and exits WITHOUT detaching. Using AttachCurrentThreadAsDaemon
 * ensures DestroyJavaVM at process exit does not hang on this thread. */
static void *worker_tls_thread(void *arg) {
  struct WorkerArgs *wa = (struct WorkerArgs *)arg;
  char err[512];
  int32_t fd = -1;
  void *h = pion_tls_connect("localhost", wa->port, 1, &fd, err, sizeof err);
  if (!h) {
    fprintf(stderr, "worker connect failed: %s\n", err);
    return NULL;
  }
  const char *req = "GET /info HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n";
  if (pion_tls_write(h, (const uint8_t *)req, (int32_t)strlen(req), err, sizeof err) != (int32_t)strlen(req)) {
    pion_tls_close(h);
    return NULL;
  }
  char resp[2048];
  int total = 0;
  for (;;) {
    int32_t n = pion_tls_read(h, (uint8_t *)(resp + total), (int32_t)sizeof(resp) - 1 - total);
    if (n <= 0) break;
    total += n;
  }
  resp[total] = '\0';
  pion_tls_close(h);
  if (strstr(resp, "200 OK") && strstr(resp, "\"sni\": \"localhost\"")) {
    wa->ok = 1;
  }
  return NULL;
}

static int read_all(void *h, char *out, int cap) {
  int total = 0;
  for (;;) {
    if (total >= cap - 1) break;
    int32_t n = pion_tls_read(h, (uint8_t *)(out + total), cap - 1 - total);
    if (n < 0) return -1;
    if (n == 0) break;
    total += n;
  }
  out[total] = '\0';
  return total;
}

int main(int argc, char **argv) {
  if (argc < 4) die("usage: driver <port> <expect_proto> <cert_pem>");
  int port = atoi(argv[1]);
  const char *expect_proto = argv[2];
  const char *cert_pem = argv[3];

  /* 1. Pre-JVM registration checks: must fail cleanly and NOT poison init. */
  const char *v0 = pion_tls_version();
  if (!strstr(v0, "no Java VM")) die("expected no-Java-VM version before set_vm");
  char err[512];
  int32_t fd = -1;
  if (pion_tls_connect("localhost", port, 1, &fd, err, sizeof err) != NULL) {
    die("connect before set_vm unexpectedly succeeded");
  }
  if (!strstr(err, "no Java VM")) die("expected no-Java-VM error before set_vm");

  /* 2. Start embedded JVM (-Xcheck:jni) and register via pion_tls_android_set_vm(). */
  JavaVM *vm = NULL;
  JNIEnv *env = NULL;
  JavaVMOption opts[1];
  opts[0].optionString = (char *)"-Xcheck:jni";
  JavaVMInitArgs vm_args;
  memset(&vm_args, 0, sizeof vm_args);
  vm_args.version = JNI_VERSION_1_6;
  vm_args.nOptions = 1;
  vm_args.options = opts;
  if (JNI_CreateJavaVM(&vm, (void **)&env, &vm_args) != JNI_OK || !vm) {
    die("JNI_CreateJavaVM failed");
  }
  pion_tls_android_set_vm(vm);

  const char *v1 = pion_tls_version();
  if (strncmp(v1, "Android SSLEngine (", 19) != 0) {
    fprintf(stderr, "unexpected version: %s\n", v1);
    die("version did not initialize after set_vm");
  }

  /* 3. Unsupported operations fail closed. */
  if (pion_tls_connect("localhost", port, 0, &fd, err, sizeof err) != NULL) {
    die("verify_cert=0 unexpectedly succeeded");
  }
  if (!strstr(err, "unsupported")) die("expected unsupported error for verify_cert=0");
  int32_t lport = 0;
  if (pion_tls_listen("127.0.0.1", 0, cert_pem, cert_pem, &fd, &lport, err, sizeof err) != NULL) {
    die("tls_listen unexpectedly succeeded");
  }
  if (!strstr(err, "unsupported")) die("expected unsupported error for tls_listen");
  if (pion_tls_accept(NULL, &fd, err, sizeof err, err, sizeof err) != NULL) {
    die("tls_accept unexpectedly succeeded");
  }

  /* 4. Untrusted self-signed cert rejected when SSL_CERT_FILE is unset. */
  unsetenv("SSL_CERT_FILE");
  if (pion_tls_connect("localhost", port, 1, &fd, err, sizeof err) != NULL) {
    die("untrusted self-signed cert unexpectedly accepted");
  }

  /* 5. Trusted via SSL_CERT_FILE: GET + protocol/cipher + SNI check. */
  setenv("SSL_CERT_FILE", cert_pem, 1);
  void *h = pion_tls_connect("localhost", port, 1, &fd, err, sizeof err);
  if (!h) {
    fprintf(stderr, "connect failed: %s\n", err);
    die("verified connect failed");
  }
  char proto[64], cipher[128], sni[128];
  pion_tls_protocol(h, proto, sizeof proto);
  pion_tls_cipher(h, cipher, sizeof cipher);
  pion_tls_peer_sni(h, sni, sizeof sni);
  if (strcmp(proto, expect_proto) != 0) {
    fprintf(stderr, "got proto=%s expect=%s\n", proto, expect_proto);
    die("protocol mismatch");
  }
  if (cipher[0] == '\0' || strcmp(sni, "localhost") != 0) {
    die("missing cipher or peer_sni");
  }
  const char *req = "GET /info HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n";
  if (pion_tls_write(h, (const uint8_t *)req, (int32_t)strlen(req), err, sizeof err) != (int32_t)strlen(req)) {
    fprintf(stderr, "write failed: %s\n", err);
    die("GET write failed");
  }
  char resp[4096];
  int rn = read_all(h, resp, sizeof resp);
  pion_tls_close(h);
  if (rn <= 0 || !strstr(resp, "\"sni\": \"localhost\"")) {
    fprintf(stderr, "bad GET resp: %s\n", resp);
    die("GET response missing SNI");
  }

  /* 6. Large 48 KiB POST /echo across multiple TLS records. */
  h = pion_tls_connect("localhost", port, 1, &fd, err, sizeof err);
  if (!h) die("POST connect failed");
  const int body_len = 49152;
  char *body = (char *)malloc((size_t)body_len + 1);
  for (int i = 0; i < body_len; i++) body[i] = (char)('A' + (i % 26));
  body[body_len] = '\0';
  char hdr[256];
  int hlen = snprintf(hdr, sizeof hdr,
      "POST /echo HTTP/1.1\r\nHost: localhost\r\nContent-Length: %d\r\nConnection: close\r\n\r\n",
      body_len);
  if (pion_tls_write(h, (const uint8_t *)hdr, hlen, err, sizeof err) != hlen) die("POST hdr write failed");
  if (pion_tls_write(h, (const uint8_t *)body, body_len, err, sizeof err) != body_len) die("POST body write failed");
  char *echo_buf = (char *)malloc((size_t)body_len + 4096);
  int en = read_all(h, echo_buf, body_len + 4096);
  pion_tls_close(h);
  if (en <= body_len) die("POST echo truncated");
  char *sep = strstr(echo_buf, "\r\n\r\n");
  if (!sep || memcmp(sep + 4, body, (size_t)body_len) != 0) die("POST echo payload mismatch");
  free(body);
  free(echo_buf);

  /* 7. Hostname mismatch ("127.0.0.1" vs DNS:localhost) rejected; wrap_fd preserves caller fd. */
  int raw_bad = tcp_connect_loopback(port);
  if (raw_bad < 0) die("tcp_connect_loopback bad failed");
  if (pion_tls_wrap_fd(raw_bad, "127.0.0.1", 1, err, sizeof err) != NULL) {
    die("hostname mismatch unexpectedly accepted");
  }
  if (fcntl(raw_bad, F_GETFD) < 0) die("wrap_fd closed caller fd on failure");
  close(raw_bad);

  /* 8. Successful wrap_fd + GET + close. */
  int raw_ok = tcp_connect_loopback(port);
  if (raw_ok < 0) die("tcp_connect_loopback ok failed");
  h = pion_tls_wrap_fd(raw_ok, "localhost", 1, err, sizeof err);
  if (!h) {
    fprintf(stderr, "wrap_fd failed: %s\n", err);
    die("wrap_fd failed");
  }
  if (pion_tls_write(h, (const uint8_t *)req, (int32_t)strlen(req), err, sizeof err) != (int32_t)strlen(req)) {
    die("wrap_fd write failed");
  }
  rn = read_all(h, resp, sizeof resp);
  pion_tls_close(h);
  if (rn <= 0 || !strstr(resp, "200 OK")) die("wrap_fd GET failed");

  /* 9. shutdown(fd, SHUT_RDWR) unblocks a pending pion_tls_read on /stall. */
  h = pion_tls_connect("localhost", port, 1, &fd, err, sizeof err);
  if (!h || fd < 0) die("stall connect failed");
  const char *stall_req = "GET /stall HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n";
  if (pion_tls_write(h, (const uint8_t *)stall_req, (int32_t)strlen(stall_req), err, sizeof err) != (int32_t)strlen(stall_req)) {
    die("stall write failed");
  }
  pthread_t th;
  pthread_create(&th, NULL, shutdown_later, &fd);
  uint8_t dummy[64];
  int32_t sr = pion_tls_read(h, dummy, (int32_t)sizeof dummy);
  pthread_join(th, NULL);
  pion_tls_close(h);
  if (sr > 0) die("stall read unexpectedly returned data");

  /* 10. External pthread attach-as-daemon GET + clean thread exit before DestroyJavaVM. */
  struct WorkerArgs wa = { port, 0 };
  pthread_t wth;
  if (pthread_create(&wth, NULL, worker_tls_thread, &wa) != 0) die("pthread_create worker failed");
  pthread_join(wth, NULL);
  if (!wa.ok) die("worker pthread TLS GET failed");

  /* 11. Trailing-dot FQDN ("localhost.") succeeds with RFC 6066 SNI normalization. */
  int raw_fqdn = tcp_connect_loopback(port);
  if (raw_fqdn < 0) die("tcp_connect_loopback fqdn failed");
  h = pion_tls_wrap_fd(raw_fqdn, "localhost.", 1, err, sizeof err);
  if (!h) {
    fprintf(stderr, "fqdn wrap_fd failed: %s\n", err);
    close(raw_fqdn);
    die("trailing-dot FQDN wrap_fd failed");
  }
  if (pion_tls_write(h, (const uint8_t *)req, (int32_t)strlen(req), err, sizeof err) != (int32_t)strlen(req)) {
    pion_tls_close(h);
    die("fqdn write failed");
  }
  rn = read_all(h, resp, sizeof resp);
  pion_tls_close(h);
  if (rn <= 0 || !strstr(resp, "\"sni\": \"localhost\"")) {
    fprintf(stderr, "bad fqdn resp: %s\n", resp);
    die("fqdn GET failed");
  }

  /* 12. Non-ASCII ALPN rejected early; 255-byte ASCII ALPN round-trips verbatim on the wire. */
  if (pion_tls_connect_ex("localhost", port, 1, 5000, "h2\xc3\xa9", &fd, err, sizeof err) != NULL ||
      !strstr(err, "ASCII")) {
    fprintf(stderr, "non-ASCII ALPN was not rejected with ASCII error: %s\n", err);
    die("non-ASCII ALPN rejection failed");
  }
  char long_alpn[256];
  long_alpn[0] = 'p';
  memset(long_alpn + 1, 'a', 254);
  long_alpn[255] = '\0';
  h = pion_tls_connect_ex("localhost", port, 1, 5000, long_alpn, &fd, err, sizeof err);
  if (!h) {
    fprintf(stderr, "connect_ex 255B ALPN failed: %s\n", err);
    die("connect_ex 255B ALPN failed");
  }
  char alpn[256];
  int32_t alpn_len = pion_tls_alpn(h, alpn, (int32_t)sizeof alpn);
  if (alpn_len != 255 || strcmp(alpn, long_alpn) != 0) {
    fprintf(stderr, "expected 255B ALPN, got len=%d\n", alpn_len);
    pion_tls_close(h);
    die("255B ALPN mismatch");
  }
  if (pion_tls_set_timeout(h, 5000, 5000) != 0) die("set_timeout failed");
  if (pion_tls_write(h, (const uint8_t *)req, (int32_t)strlen(req), err, sizeof err) != (int32_t)strlen(req)) {
    pion_tls_close(h);
    die("ALPN GET write failed");
  }
  rn = read_all(h, resp, sizeof resp);
  pion_tls_close(h);
  if (rn <= 0 || !strstr(resp, "200 OK") || !strstr(resp, long_alpn)) {
    fprintf(stderr, "ALPN GET resp missing server ALPN: %s\n", resp);
    die("ALPN GET failed");
  }

  /* 13. Deterministic gated Timeout (25 ms default) + reuse + timeout_ms=-1 infinite override. */
  h = pion_tls_connect_ex("localhost", port, 1, 5000, NULL, &fd, err, sizeof err);
  if (!h) die("gate connect failed");
  if (pion_tls_set_timeout(h, 25, 5000) != 0) die("set_timeout(25) failed");
  const char *gate_req = "GET /gate HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n";
  if (pion_tls_write(h, (const uint8_t *)gate_req, (int32_t)strlen(gate_req), err, sizeof err) != (int32_t)strlen(gate_req)) {
    pion_tls_close(h);
    die("gate write failed");
  }
  uint8_t dbuf[1024];
  int32_t tr = pion_tls_read_ex(h, dbuf, (int32_t)sizeof dbuf, 0, err, sizeof err);
  if (tr != -2) {
    fprintf(stderr, "expected -2 timeout on /gate, got %d (err=%s)\n", tr, err);
    pion_tls_close(h);
    die("read_ex did not return -2 on timeout");
  }
  const char *go = "GO\n";
  if (pion_tls_write(h, (const uint8_t *)go, 3, err, sizeof err) != 3) {
    pion_tls_close(h);
    die("gate GO write failed");
  }
  int dtotal = 0;
  char dresp[2048];
  for (;;) {
    /* timeout_ms = -1 must override the 25 ms default without returning EAGAIN. */
    int32_t n = pion_tls_read_ex(h, (uint8_t *)(dresp + dtotal), (int32_t)sizeof(dresp) - 1 - dtotal, -1, err, sizeof err);
    if (n < 0) {
      fprintf(stderr, "post-timeout read_ex(-1) error %d: %s\n", n, err);
      pion_tls_close(h);
      die("post-timeout read_ex(-1) failed");
    }
    if (n == 0) break;
    dtotal += n;
  }
  dresp[dtotal] = '\0';
  pion_tls_close(h);
  if (!strstr(dresp, "gated-ok")) {
    fprintf(stderr, "bad gated resp: %s\n", dresp);
    die("post-timeout read_ex payload mismatch");
  }

  /* 14. Truncated mid-record EOF must return -1 (Error), not 0 (clean Eof). */
  h = pion_tls_connect_ex("localhost", port, 1, 5000, NULL, &fd, err, sizeof err);
  if (!h) die("trunc connect failed");
  const char *trunc_req = "GET /trunc HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n";
  if (pion_tls_write(h, (const uint8_t *)trunc_req, (int32_t)strlen(trunc_req), err, sizeof err) != (int32_t)strlen(trunc_req)) {
    pion_tls_close(h);
    die("trunc write failed");
  }
  int32_t trunc_r = pion_tls_read_ex(h, dbuf, (int32_t)sizeof dbuf, 5000, err, sizeof err);
  int32_t trunc_code;
  int32_t trunc_kind = pion_tls_last_io_error(h, &trunc_code);
  pion_tls_close(h);
  if (trunc_kind != PION_IOERR_UNEXPECTED_EOF || trunc_code != 0) die("wrong /trunc transport cause");
  if (trunc_r != -1) {
    fprintf(stderr, "expected -1 error on /trunc, got %d (err=%s)\n", trunc_r, err);
    die("truncated mid-record EOF did not return -1");
  }

  /* 15. Cross-thread pion_tls_wake: pre-armed coalesced wake, blocked infinite read
   *     woken cleanly with -3, session reuse after wake, plus > 65535-byte ALPN rejection. */
  {
    size_t big_sz = 256 * 256;
    char *big_alpn = (char *)malloc(big_sz);
    if (!big_alpn) die("oom");
    size_t pos = 0;
    for (int i = 0; i < 256; i++) {
      if (i > 0) big_alpn[pos++] = ',';
      memset(big_alpn + pos, 'a', 255);
      pos += 255;
    }
    big_alpn[pos] = '\0';
    if (pion_tls_connect_ex("localhost", port, 1, 5000, big_alpn, &fd, err, sizeof err) != NULL ||
        !strstr(err, "65535")) {
      fprintf(stderr, "expected 65535 ALPN error, got: %s\n", err);
      free(big_alpn);
      die("oversized ALPN was not rejected");
    }
    free(big_alpn);
  }
  h = pion_tls_connect_ex("localhost", port, 1, 5000, NULL, &fd, err, sizeof err);
  if (!h) die("wake connect failed");
  if (pion_tls_write(h, (const uint8_t *)gate_req, (int32_t)strlen(gate_req), err, sizeof err) != (int32_t)strlen(gate_req)) {
    pion_tls_close(h);
    die("wake gate write failed");
  }
  /* 15a. Pre-armed coalesced wake -> immediate -3. */
  if (pion_tls_wake(h) != 0 || pion_tls_wake(h) != 0) {
    pion_tls_close(h);
    die("pre-armed pion_tls_wake failed");
  }
  int32_t wr1 = pion_tls_read_ex(h, dbuf, (int32_t)sizeof dbuf, -1, err, sizeof err);
  if (wr1 != -3) {
    fprintf(stderr, "expected -3 pre-armed wake, got %d (err=%s)\n", wr1, err);
    pion_tls_close(h);
    die("pre-armed wake did not return -3");
  }
  /* 15b. Blocked infinite read woken from another thread via generation-tagged token after 60 ms -> -3. */
  int64_t tok15 = pion_tls_wake_token_of(h);
  if (tok15 <= 0) {
    pion_tls_close(h);
    die("pion_tls_wake_token_of returned non-positive token");
  }
  pthread_t wkt;
  if (pthread_create(&wkt, NULL, wake_later, h) != 0) {
    pion_tls_close(h);
    die("pthread_create wake_later failed");
  }
  int32_t wr2 = pion_tls_read_ex(h, dbuf, (int32_t)sizeof dbuf, -1, err, sizeof err);
  pthread_join(wkt, NULL);
  if (wr2 != -3) {
    fprintf(stderr, "expected -3 blocked wake, got %d (err=%s)\n", wr2, err);
    pion_tls_close(h);
    die("blocked wake did not return -3");
  }
  if (pion_tls_wake_token(tok15) != 0) {
    pion_tls_close(h);
    die("pion_tls_wake_token failed on open handle");
  }
  if (pion_tls_read_ex(h, dbuf, (int32_t)sizeof dbuf, -1, err, sizeof err) != -3) {
    pion_tls_close(h);
    die("pion_tls_wake_token did not produce -3");
  }
  /* 15c. Session remains reusable after wake. */
  if (pion_tls_write(h, (const uint8_t *)go, 3, err, sizeof err) != 3) {
    pion_tls_close(h);
    die("post-wake GO write failed");
  }
  dtotal = 0;
  for (;;) {
    int32_t n = pion_tls_read_ex(h, (uint8_t *)(dresp + dtotal), (int32_t)sizeof(dresp) - 1 - dtotal, -1, err, sizeof err);
    if (n < 0) {
      fprintf(stderr, "post-wake read_ex error %d: %s\n", n, err);
      pion_tls_close(h);
      die("post-wake read_ex failed");
    }
    if (n == 0) break;
    dtotal += n;
  }
  dresp[dtotal] = '\0';
  pion_tls_close(h);
  if (pion_tls_wake_token(tok15) != -1) {
    die("stale pion_tls_wake_token succeeded after pion_tls_close");
  }
  if (!strstr(dresp, "gated-ok")) {
    fprintf(stderr, "bad post-wake resp: %s\n", dresp);
    die("post-wake payload mismatch");
  }

  /* 16. Continuous inbound stream anti-starvation on Android SSLEngine. */
  h = pion_tls_connect_ex("localhost", port, 1, 5000, NULL, &fd, err, sizeof err);
  if (!h) die("stream connect failed");
  int64_t tok16 = pion_tls_wake_token_of(h);
  const char *stream_req = "GET /stream HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n";
  if (pion_tls_write(h, (const uint8_t *)stream_req, (int32_t)strlen(stream_req), err, sizeof err) != (int32_t)strlen(stream_req)) {
    pion_tls_close(h);
    die("stream write failed");
  }
  size_t s_cap = 300000;
  char *s_buf = (char *)malloc(s_cap);
  if (!s_buf) die("oom stream buf");
  int s_total = 0;
  int32_t first_n = pion_tls_read_ex(h, (uint8_t *)s_buf, 4096, 5000, err, sizeof err);
  if (first_n <= 0) {
    pion_tls_close(h);
    free(s_buf);
    die("stream first read failed");
  }
  s_total += first_n;
  if (pion_tls_wake_token(tok16) != 0) {
    pion_tls_close(h);
    free(s_buf);
    die("stream pion_tls_wake_token failed");
  }
  int32_t w_mid = pion_tls_read_ex(h, (uint8_t *)(s_buf + s_total), 4096, 5000, err, sizeof err);
  if (w_mid != -3) {
    fprintf(stderr, "stream wake starved: got %d instead of -3 (err=%s)\n", w_mid, err);
    pion_tls_close(h);
    free(s_buf);
    die("stream wake starved");
  }
  for (;;) {
    int32_t n = pion_tls_read_ex(h, (uint8_t *)(s_buf + s_total), (int32_t)(s_cap - 1 - (size_t)s_total), 5000, err, sizeof err);
    if (n < 0) {
      fprintf(stderr, "stream drain failed: %d (%s)\n", n, err);
      pion_tls_close(h);
      free(s_buf);
      die("stream drain failed");
    }
    if (n == 0) break;
    s_total += n;
  }
  s_buf[s_total] = '\0';
  pion_tls_close(h);
  char *s_sep = strstr(s_buf, "\r\n\r\n");
  if (!s_sep || (s_total - (int)((s_sep + 4) - s_buf)) != 262144) {
    fprintf(stderr, "stream body len mismatch: total=%d\n", s_total);
    free(s_buf);
    die("stream integrity mismatch");
  }
  free(s_buf);

  /* 17. Close right after a large write, with TLS 1.3 session tickets unread: the
   *     server must get all of it and a clean end. */
  {
    const char *up_req = "POST /upload HTTP/1.1\r\nHost: localhost\r\nContent-Length: 1048576\r\n\r\n";
    char *up = (char *)malloc(1048576);
    if (!up) die("oom upload");
    memset(up, 'u', 1048576);
    for (int i = 0; i < 8; i++) {
      h = pion_tls_connect_ex("localhost", port, 1, 5000, NULL, &fd, err, sizeof err);
      if (!h) die("upload connect failed");
      if (pion_tls_write(h, (const uint8_t *)up_req, (int32_t)strlen(up_req), err, sizeof err) != (int32_t)strlen(up_req) ||
          pion_tls_write(h, (const uint8_t *)up, 1048576, err, sizeof err) != 1048576) {
        die("upload write failed");
      }
      pion_tls_close(h);
    }
    free(up);
  }

  printf("ANDROID_JVM_TLS_OK proto=%s cipher=%s alpn_len=%d version=%s\n", proto, cipher, alpn_len, v1);
  (*vm)->DestroyJavaVM(vm);
  return 0;
}
CEOF

"$CC_BIN" -std=c11 -O2 -Wall -Wextra -Werror ${EXTRA_CFLAGS:-} \
  -I"$TLS_DIR/csrc" -I"$TLS_DIR/../ioerr/csrc" -I"$JDK_HOME/include" -I"$JDK_HOME/include/$JNI_MD" \
  "$TMP/driver.c" "$TLS_DIR/csrc/tls_android.c" \
  -L"$JDK_HOME/lib/server" -Wl,-rpath,"$JDK_HOME/lib/server" -ljvm -lpthread \
  -o "$TMP/driver"

cat > "$TMP/server.py" <<'PYEOF'
import json, socket, ssl, sys, time
cert, key, maxver, count = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4])
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain(cert, key)
ctx.minimum_version = ssl.TLSVersion.TLSv1_2
if maxver == "1.2":
    ctx.maximum_version = ssl.TLSVersion.TLSv1_2
LONG_ALPN = "p" + ("a" * 254)
ctx.set_alpn_protocols([LONG_ALPN, "http/1.1"])
seen = {"sni": ""}
def on_sni(sslobj, name, c):
    seen["sni"] = name or ""
ctx.sni_callback = on_sni
srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("127.0.0.1", 0))
srv.listen(8)
srv.settimeout(30)
print(srv.getsockname()[1], flush=True)
refusals = 0
cut = []
for _ in range(count):
    raw, _ = srv.accept()
    raw.settimeout(5)
    seen["sni"] = ""
    try:
        s = ctx.wrap_socket(raw, server_side=True, suppress_ragged_eofs=False)
    except (ssl.SSLError, OSError):
        refusals += 1
        raw.close()
        continue
    data = b""
    try:
        while b"\r\n\r\n" not in data:
            chunk = s.recv(65536)
            if not chunk:
                break
            data += chunk
    except (ssl.SSLError, OSError):
        pass
    if not data:
        refusals += 1
        s.close()
        continue
    head, _, body = data.partition(b"\r\n\r\n")
    lines = head.decode().split("\r\n")
    method, path, _ = lines[0].split(" ")
    clen = 0
    for ln in lines[1:]:
        k, _, v = ln.partition(":")
        if k.strip().lower() == "content-length":
            clen = int(v.strip())
    if path == "/upload":
        end = "end"
        try:
            while chunk := s.recv(65536):
                body += chunk
        except (ssl.SSLError, OSError) as e:
            end = str(e)
        if len(body) != clen or end != "end":
            cut.append("%d of %d bytes, %s" % (len(body), clen, end))
        s.close()
        continue
    while len(body) < clen:
        body += s.recv(65536)
    if path == "/stall":
        try:
            s.recv(16)
        except (ssl.SSLError, OSError):
            pass
        s.close()
        continue
    if path == "/gate":
        buf = b""
        while b"\n" not in buf:
            ch = s.recv(64)
            if not ch:
                break
            buf += ch
        # Sleep 120 ms (> 25 ms default timeout) to prove timeout_ms=-1 overrides default cleanly.
        time.sleep(0.12)
        out = b"gated-ok"
    elif path == "/trunc":
        try:
            socket.socket.sendall(s, b"\x17\x03\x03\x00\x20\xaa\xaa\xaa\xaa\xaa")
        except OSError:
            pass
        socket.socket.close(s)
        continue
    elif path == "/stream":
        chunk_s = b"0123456789abcdef" * 256  # 4096 B
        total_s = len(chunk_s) * 64  # 262144 B
        s.sendall(b"HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: %d\r\nConnection: close\r\n\r\n" % total_s)
        try:
            for _ in range(64):
                s.sendall(chunk_s)
            s.unwrap()
        except (ssl.SSLError, OSError):
            pass
        s.close()
        continue
    elif path == "/echo" and method == "POST":
        out = body
    else:
        out = json.dumps({"version": s.version(), "sni": seen["sni"], "cipher": s.cipher()[0], "alpn": s.selected_alpn_protocol() or ""}).encode()
    s.sendall(b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n" % len(out) + out)
    try:
        s.unwrap()
    except (ssl.SSLError, OSError):
        pass
    s.close()
if cut:
    print("FAIL: %d of 8 uploads cut short by the close: %s" % (len(cut), cut[0]), file=sys.stderr)
sys.exit(0 if refusals == 2 and not cut else 1)
PYEOF

TLS_VERSIONS="1.3 1.2"
if ! "$PYTHON" -c 'import ssl, sys; sys.exit(0 if ssl.HAS_TLSv1_3 else 1)' 2>/dev/null; then
  if [ "${GITHUB_ACTIONS:-}" = true ]; then
    echo "FAIL: $PYTHON has no TLS 1.3, so CI would only test TLS 1.2" >&2
    exit 1
  fi
  TLS_VERSIONS="1.2"
fi

for VER in $TLS_VERSIONS; do
  rm -f "$TMP/server.rc" "$TMP/client.rc" "$TMP/driver.log"
  { "$PYTHON" "$TMP/server.py" "$TMP/cert.pem" "$TMP/key.pem" "$VER" 21; echo $? > "$TMP/server.rc"; } | {
    if read PORT && [ -n "$PORT" ]; then
      PORT="$(printf '%s' "$PORT" | tr -d '\r')"
      set +e
      "$TMP/driver" "$PORT" "TLSv$VER" "$TMP/cert.pem" >"$TMP/driver.log" 2>&1
      echo $? > "$TMP/client.rc"
      set -e
      cat "$TMP/driver.log"
    else
      echo "FAIL: server did not report port" >&2
    fi
    cat
  }
  SRV_RC="$(cat "$TMP/server.rc" 2>/dev/null || echo missing)"
  CLI_RC="$(cat "$TMP/client.rc" 2>/dev/null || echo missing)"
  if [ "$SRV_RC" != "0" ] || [ "$CLI_RC" != "0" ]; then
    echo "FAIL: Android JVM TLS E2E failed for TLSv$VER (client=$CLI_RC server=$SRV_RC)" >&2
    exit 1
  fi
  if grep -q "WARNING in native method:" "$TMP/driver.log"; then
    echo "FAIL: -Xcheck:jni reported JNI warnings during TLSv$VER E2E" >&2
    exit 1
  fi
done

echo "[SUMMARY] std/tls android_host_jvm=ok versions=\"$TLS_VERSIONS\" check_jni=clean"
echo "std/tls Android SSLEngine host-JVM E2E PASSED (TLS: $TLS_VERSIONS)"
