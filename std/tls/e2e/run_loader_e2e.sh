#!/bin/sh
# Linux only: std/tls loads the system OpenSSL at run time instead of linking it.
#
#   [CC=cc] [PYTHON=python3] sh std/tls/e2e/run_loader_e2e.sh <pionc>
#
#   1. Building needs no OpenSSL header: preprocessing csrc/tls_openssl.c
#      includes nothing under openssl/.
#   2. A program using std/fetch (http:// only) and the TLS probe NEED only
#      glibc's own libraries (no libssl / libcrypto), and an http://-only run
#      never maps libssl.
#   3. With the system OpenSSL, the probe reports a loaded backend.
#   4. Fake libraries put first on LD_LIBRARY_PATH stand in for a system
#      without a usable OpenSSL; every TLS entry must fail with an error that
#      names each candidate and why, without crashing, while http:// works:
#        a. libssl.so.{4,3,1.1} that cannot be loaded (missing dependency)
#        b. ... that load but lack SSL_CTX_new
#        c. ... that are complete but report version 1.1.0
#      d. Only libssl.so.4 is a too-old fake: the loader moves on to the
#         next candidate (a link to this system's real libssl).
#   5. The C backend linked into a small C harness: SIGPIPE is left alone
#      while TLS is unavailable and ignored once it is; `-static` and
#      `-static-pie` builds report "statically linked".
#   Cross builds (`<host>-gnu.2.28` from zig's own headers, `-musl` static)
#   are covered by tests/e2e/cross_toolchain/run_e2e.sh.
set -eu
PIONC="$1"
PYTHON="${PYTHON:-python3}"
CC="${CC:-cc}"
if [ "$(uname -s)" != Linux ]; then
  echo "SKIP: tls loader e2e (Linux only)"
  exit 0
fi
HERE="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
TLS_DIR="$(CDPATH= cd -- "$HERE/.." && pwd)"
FETCH_DIR="$(CDPATH= cd -- "$HERE/../../fetch" && pwd)"
TMP="$(mktemp -d)"
SRV_PID=""
cleanup() {
  if [ -n "$SRV_PID" ]; then kill "$SRV_PID" 2>/dev/null || true; fi
  rm -rf "$TMP"
}
trap cleanup EXIT
unset http_proxy HTTP_PROXY https_proxy HTTPS_PROXY all_proxy ALL_PROXY no_proxy NO_PROXY
T0=$(date +%s)
# Skipped checks, repeated in the summary line (CI shows only that line).
SKIPPED=""

fail() {
  echo "FAIL: tls loader e2e: $*" >&2
  exit 1
}

# 1. No OpenSSL header is needed (or used) to build the Linux backend.
"$CC" -std=c11 -I"$TLS_DIR/../ioerr/csrc" -H -fsyntax-only "$TLS_DIR/csrc/tls_openssl.c" 2> "$TMP/includes.txt" ||
  fail "tls_openssl.c does not compile: $(cat "$TMP/includes.txt")"
if grep -q 'openssl/' "$TMP/includes.txt"; then
  fail "tls_openssl.c includes OpenSSL headers: $(grep 'openssl/' "$TMP/includes.txt" | head -3)"
fi
echo "ok: tls_openssl.c builds with no OpenSSL header ($(grep -c '^\.' "$TMP/includes.txt") headers, none under openssl/)"

# 2. NEEDED entries: glibc's own libraries only; and no DT_RPATH / DT_RUNPATH,
#    so the bare sonames are looked up only where the system loader looks.
check_needed() {
  if readelf -d "$1" | grep -q -E '\((RPATH|RUNPATH)\)'; then
    fail "$1 has an RPATH / RUNPATH: $(readelf -d "$1" | grep -E 'RPATH|RUNPATH')"
  fi
  NEEDED="$(readelf -d "$1" | sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p' | tr '\n' ' ')"
  for lib in $NEEDED; do
    case "$lib" in
      libc.so.* | libm.so.* | libdl.so.* | libpthread.so.* | librt.so.* | ld-linux*.so.*) ;;
      *) fail "$1 NEEDs $lib (all: $NEEDED)" ;;
    esac
  done
  echo "ok: $(basename "$1") NEEDED: $NEEDED(no RPATH / RUNPATH)"
}
mkdir -p "$TMP/httponly"
cat > "$TMP/httponly/pion.toml" <<EOF
[package]
name = "tls_loader_httponly"
version = "0.1.0"

[dependencies]
fetch = { path = "$FETCH_DIR" }
EOF
cat > "$TMP/httponly/main.pion" <<'EOF'
import "fetch"

pub fn main(w : World) -> Int {
  let args = world_args(w)
  match fetch::get(w, args[1]) {
    Ok(r) => {
      io_println(w, "status " + r.status.to_string())
      0
    }
    Err(e) => {
      io_eprintln(w, e.to_string())
      1
    }
  }
}
EOF
"$PIONC" build -o "$TMP/httponly_bin" "$TMP/httponly"
"$PIONC" build -o "$TMP/probe" "$HERE/probe"
check_needed "$TMP/httponly_bin"
check_needed "$TMP/probe"
# The certificate identity type is decided by std/tls, never guessed by
# OpenSSL: the backend resolves X509_VERIFY_PARAM_set1_host /
# X509_VERIFY_PARAM_set1_ip_asc and no SSL_set1_host / SSL_add1_host (which
# would let OpenSSL decide whether a name is an IP address).
grep -a -q 'X509_VERIFY_PARAM_set1_host' "$TMP/probe" || fail "probe lacks X509_VERIFY_PARAM_set1_host"
grep -a -q 'X509_VERIFY_PARAM_set1_ip_asc' "$TMP/probe" || fail "probe lacks X509_VERIFY_PARAM_set1_ip_asc"
if grep -a -q -E 'SSL_(set|add)1_host' "$TMP/probe"; then
  fail "the backend references SSL_set1_host / SSL_add1_host"
fi
echo "ok: identity is set through X509_VERIFY_PARAM_set1_host / _set1_ip_asc only (no SSL_set1_host)"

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
  -config "$TMP/req.cnf" -keyout "$TMP/key.pem" -out "$TMP/cert.pem" 2>/dev/null

# A plain HTTP server for the http:// checks. Its port arrives through a FIFO
# that the shell opens for writing before Python starts, so a server that dies
# early closes it and `read` sees EOF instead of blocking. `-I`: the script's
# directory must not shadow the standard library.
mkfifo "$TMP/port.fifo"
cat > "$TMP/plain_server.py" <<'PYEOF'
import http.server
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = b"plain-ok"
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, *a):
        pass
class S(http.server.ThreadingHTTPServer):
    def handle_error(self, request, client_address):
        pass  # a client that reads only the status line and hangs up
srv = S(("127.0.0.1", 0), H)
print(srv.server_address[1], flush=True)
srv.serve_forever()
PYEOF
"$PYTHON" -I "$TMP/plain_server.py" > "$TMP/port.fifo" &
SRV_PID=$!
HTTP_PORT=""
read HTTP_PORT < "$TMP/port.fifo" || true
[ -n "$HTTP_PORT" ] || fail "http server reported no port"
URL="http://127.0.0.1:$HTTP_PORT/"

OUT="$(LD_DEBUG=libs "$TMP/httponly_bin" "$URL" 2> "$TMP/ld_debug.txt")" || fail "http:// fetch failed: $(tail -3 "$TMP/ld_debug.txt")"
[ "$OUT" = "status 200" ] || fail "http:// fetch printed: $OUT"
if grep -q 'libssl\|libcrypto' "$TMP/ld_debug.txt"; then
  fail "an http://-only run loaded OpenSSL: $(grep 'libssl\|libcrypto' "$TMP/ld_debug.txt" | head -2)"
fi
echo "ok: http:// fetch 200 without mapping libssl or libcrypto"

# 3. The system OpenSSL.
"$TMP/probe" loaded

# 4. Fake libraries.
SYMS="OpenSSL_version_num OpenSSL_version TLS_client_method TLS_server_method SSL_CTX_new SSL_CTX_free
SSL_CTX_ctrl SSL_CTX_set_default_verify_paths SSL_CTX_set_verify SSL_CTX_use_certificate_chain_file
SSL_CTX_use_PrivateKey_file SSL_CTX_check_private_key SSL_CTX_set_alpn_select_cb SSL_new SSL_free SSL_ctrl
SSL_set_fd SSL_get0_param SSL_set_alpn_protos SSL_connect SSL_accept SSL_get_error SSL_get_verify_result
SSL_get_version SSL_get_current_cipher SSL_CIPHER_get_name SSL_get_servername SSL_get0_alpn_selected
SSL_write SSL_read SSL_shutdown SSL_select_next_proto ERR_get_error ERR_error_string_n
X509_VERIFY_PARAM_set1_host X509_VERIFY_PARAM_set1_ip_asc X509_verify_cert_error_string"
# $1: dir, $2: symbol to leave out ("" = none), $3: OpenSSL_version_num value.
make_fake() {
  mkdir -p "$1"
  {
    echo '#include <stdlib.h>'
    for s in $SYMS; do
      [ "$s" = "$2" ] && continue
      if [ "$s" = OpenSSL_version_num ]; then
        echo "unsigned long OpenSSL_version_num(void) { return $3UL; }"
      else
        echo "void $s(void) { abort(); }"
      fi
    done
  } > "$1/fake.c"
  "$CC" -fPIC -c "$1/fake.c" -o "$1/fake.o"
  for so in libssl.so.4 libssl.so.3 libssl.so.1.1; do
    "$CC" -shared -fPIC -o "$1/$so" -Wl,-soname,"$so" "$1/fake.o"
  done
}
# a. Unloadable: each fake NEEDs a library that does not exist.
mkdir -p "$TMP/fake_a"
echo 'int pion_absent_dep(void) { return 0; }' > "$TMP/fake_a/dep.c"
"$CC" -shared -fPIC -o "$TMP/fake_a/libpion_absent_dep.so" "$TMP/fake_a/dep.c"
echo 'int pion_absent_dep(void); int SSL_new(void) { return pion_absent_dep(); }' > "$TMP/fake_a/ssl.c"
"$CC" -fPIC -c "$TMP/fake_a/ssl.c" -o "$TMP/fake_a/ssl.o"
for so in libssl.so.4 libssl.so.3 libssl.so.1.1; do
  "$CC" -shared -fPIC -o "$TMP/fake_a/$so" -Wl,-soname,"$so" "$TMP/fake_a/ssl.o" \
    -L"$TMP/fake_a" -lpion_absent_dep
done
rm "$TMP/fake_a/libpion_absent_dep.so"
LD_LIBRARY_PATH="$TMP/fake_a" "$TMP/probe" unavailable "$HTTP_PORT" "$TMP/cert.pem" "$TMP/key.pem" \
  "no usable system OpenSSL 1.1.1 or newer" "libssl.so.4: " "libssl.so.3: " "libssl.so.1.1: " \
  "libpion_absent_dep.so"
echo "ok: (a) no loadable libssl"
# b. Loadable, but SSL_CTX_new is missing.
make_fake "$TMP/fake_b" SSL_CTX_new 0x30000000
LD_LIBRARY_PATH="$TMP/fake_b" "$TMP/probe" unavailable "$HTTP_PORT" "$TMP/cert.pem" "$TMP/key.pem" \
  "libssl.so.4: missing symbol SSL_CTX_new" "libssl.so.3: missing symbol SSL_CTX_new" \
  "libssl.so.1.1: missing symbol SSL_CTX_new"
echo "ok: (b) libssl without SSL_CTX_new"
# c. Complete, but version 1.1.0 (0x1010000f) is below the 1.1.1 minimum.
make_fake "$TMP/fake_c" "" 0x1010000f
LD_LIBRARY_PATH="$TMP/fake_c" "$TMP/probe" unavailable "$HTTP_PORT" "$TMP/cert.pem" "$TMP/key.pem" \
  "libssl.so.4: version 0x1010000f is older than the required 1.1.1" \
  "libssl.so.3: version 0x1010000f is older" "libssl.so.1.1: version 0x1010000f is older"
echo "ok: (c) libssl older than 1.1.1"
# d. A too-old libssl.so.4 is skipped for the next candidate. The fixture
#    provides that candidate itself: `libssl.so.3` is a link to whichever
#    supported libssl this system has (even when that is only OpenSSL 4).
REAL_SSL="$({ ldconfig -p 2>/dev/null || /sbin/ldconfig -p 2>/dev/null; } |
  sed -n 's/^[[:space:]]*libssl\.so\.\(4\|3\|1\.1\) .*=> \(.*\)$/\2/p' | head -1)"
if [ -n "$REAL_SSL" ] && [ -f "$REAL_SSL" ]; then
  mkdir -p "$TMP/fake_d"
  cp "$TMP/fake_c/libssl.so.4" "$TMP/fake_d/"
  ln -s "$REAL_SSL" "$TMP/fake_d/libssl.so.3"
  LD_LIBRARY_PATH="$TMP/fake_d" "$TMP/probe" loaded
  echo "ok: (d) too-old libssl.so.4 skipped for the next candidate ($REAL_SSL)"
else
  echo "SKIP: tls loader (d) fallback (no libssl.so.{4,3,1.1} in the ldconfig cache)"
  SKIPPED="$SKIPPED (d)-fallback"
fi

# 5. The C backend on its own: SIGPIPE and statically linked programs.
cat > "$TMP/harness.c" <<'CEOF'
#define _GNU_SOURCE
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>
#include "tls_abi.h"

static void on_pipe(int s) {
  (void)s;
}

static int pipe_handler_is(void (*h)(int)) {
  struct sigaction sa;
  sigaction(SIGPIPE, NULL, &sa);
  return sa.sa_handler == h;
}

int main(int argc, char **argv) {
  char err[512];
  int32_t fd = -1;
  int32_t port = 0;
  if (argc == 2 && strcmp(argv[1], "version") == 0) {
    puts(pion_tls_version());
    return 0;
  }
  struct sigaction sa;
  memset(&sa, 0, sizeof(sa));
  sa.sa_handler = on_pipe;
  sigaction(SIGPIPE, &sa, NULL);
  if (argc == 2 && strcmp(argv[1], "unavailable") == 0) {
    /* No usable OpenSSL: every entry fails and the caller's SIGPIPE handler,
     * needed for its own plain-socket fallback, stays installed. */
    int sv[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) != 0) {
      return 2;
    }
    void *h1 = pion_tls_connect_ex("localhost", 1, 1, 0, NULL, &fd, err, sizeof(err));
    int ok1 = !h1 && strncmp(err, "TLS unavailable: ", 17) == 0;
    void *h2 = pion_tls_wrap_fd(sv[0], "localhost", 1, err, sizeof(err));
    int ok2 = !h2 && strncmp(err, "TLS unavailable: ", 17) == 0 && write(sv[0], "x", 1) == 1;
    int64_t h3 = pion_tls_listen_ex("127.0.0.1", 0, "c.pem", "k.pem", NULL, &fd, &port, err, sizeof(err));
    int ok3 = !h3 && strncmp(err, "TLS unavailable: ", 17) == 0;
    int kept = pipe_handler_is(on_pipe);
    printf("connect=%d wrap_fd=%d listen=%d sigpipe_handler_kept=%d\n", ok1, ok2, ok3, kept);
    return ok1 && ok2 && ok3 && kept ? 0 : 1;
  }
  if (argc == 2 && strcmp(argv[1], "available") == 0) {
    /* With OpenSSL the backend ignores SIGPIPE as before (connection refused). */
    void *h = pion_tls_connect_ex("127.0.0.1", 1, 1, 0, NULL, &fd, err, sizeof(err));
    int ign = pipe_handler_is(SIG_IGN);
    printf("connect failed=%d (%s) sigpipe_ignored=%d\n", !h, err, ign);
    if (h || strncmp(err, "TLS unavailable", 15) == 0 || !ign) {
      return 1;
    }
    /* The backend itself refuses a `:` host that is not a bare IPv6 address
     * (even if called directly, bypassing std/tls), before any lookup. */
    const char *bad[] = {"fe80::1%lo", "[::1]", "localhost:443", "::ffff:127.1"};
    for (int i = 0; i < 4; i++) {
      int sv[2];
      if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) != 0) {
        return 2;
      }
      void *c1 = pion_tls_connect_ex(bad[i], 443, 1, 0, NULL, &fd, err, sizeof(err));
      int ok1 = !c1 && strncmp(err, "unsupported IPv6 host", 21) == 0 && fd == -1;
      void *c2 = pion_tls_wrap_fd(sv[0], bad[i], 1, err, sizeof(err));
      int ok2 = !c2 && strncmp(err, "unsupported IPv6 host", 21) == 0 && write(sv[0], "x", 1) == 1;
      printf("backend refuses `%s`: connect=%d wrap_fd=%d\n", bad[i], ok1, ok2);
      close(sv[0]);
      close(sv[1]);
      if (!ok1 || !ok2) {
        return 1;
      }
    }
    return 0;
  }
  return 2;
}
CEOF
# Only the link mode varies. PIE objects work in all three executables.
for src in "$TMP/harness.c" "$TLS_DIR/csrc/tls_openssl.c"; do
  "$CC" -std=c11 -O1 -pthread -fPIE -I"$TLS_DIR/csrc" -I"$TLS_DIR/../ioerr/csrc" \
    -c "$src" -o "$TMP/${src##*/}.o"
done
link_harness() {
  "$CC" -pthread "$@" "$TMP/harness.c.o" "$TMP/tls_openssl.c.o" -ldl
}
link_harness -o "$TMP/harness"
"$TMP/harness" available || fail "harness: SIGPIPE not ignored with OpenSSL available"
LD_LIBRARY_PATH="$TMP/fake_a" "$TMP/harness" unavailable || fail "harness: SIGPIPE disposition changed without OpenSSL"
echo "ok: SIGPIPE left alone while TLS is unavailable, ignored once it is; the backend refuses non-bare IPv6 hosts"
for mode in -static -static-pie; do
  if link_harness "$mode" -o "$TMP/harness$mode" 2> "$TMP/static.err"; then
    readelf -l "$TMP/harness$mode" | grep -q INTERP && fail "harness$mode has an ELF interpreter"
    V="$("$TMP/harness$mode" version)"
    case "$V" in
      "OpenSSL (unavailable: this program is statically linked"*) echo "ok: $mode build: $V" ;;
      *) fail "$mode build: tls_version = $V" ;;
    esac
  else
    echo "SKIP: tls loader $mode harness (the C toolchain cannot link $mode: $(tail -1 "$TMP/static.err"))"
    SKIPPED="$SKIPPED $mode-harness"
  fi
done

echo "[SUMMARY] std/tls loader e2e: OK ($(( $(date +%s) - T0 ))s; SKIPPED:${SKIPPED:- none})"
