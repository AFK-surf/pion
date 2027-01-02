#!/bin/sh
# std/fetch end to end over loopback. Every HTTP server runs inside the test
# process (origin, second origin, forward proxy with CONNECT, TLS origin,
# silent socket): bodies, headers, redirects, timeouts, proxies, header
# injection, malformed responses, streaming and downloads; then 100 MiB
# downloads whose peak RSS must stay bounded.
#
#   [PYTHON=python3] sh std/fetch/e2e/run_e2e.sh <pionc>
#
# The Python helper provides an abruptly terminated TLS origin, an IPv6 [::1]
# origin and, on Linux only, a listener whose accept queue is full
# (Linux drops further SYNs, so a plain TCP connect hangs until the caller's
# deadline; macOS resets them and Windows fails them on its own, so the plain
# connect-timeout case is skipped there, while the TLS-handshake connect
# timeout runs everywhere). Its ports arrive through a pipe (no
# sleeps). The TLS origin uses a throw-away self-signed `localhost`
# certificate trusted through SSL_CERT_FILE; platforms whose TLS backend has
# no server side (Windows Schannel) skip the HTTPS cases.
set -eu
PIONC="$1"
PYTHON="${PYTHON:-python3}"
HERE="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
unset http_proxy HTTP_PROXY https_proxy HTTPS_PROXY all_proxy ALL_PROXY no_proxy NO_PROXY REQUEST_METHOD

# A config file rather than `-subj /CN=...`: MSYS2 would rewrite that argument as a path.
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
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -config "$TMP/req.cnf" \
  -keyout "$TMP/key.pem" -out "$TMP/cert.pem" 2>"$TMP/openssl.err" || {
  echo "FAIL: openssl req" >&2
  cat "$TMP/openssl.err" >&2
  exit 1
}
"$PIONC" build -o "$TMP/fetch_e2e" "$HERE/app"
mkdir -p "$TMP/dl"
if command -v cygpath >/dev/null 2>&1; then
  CERT_ENV="$(cygpath -w "$TMP/cert.pem")"
else
  CERT_ENV="$TMP/cert.pem"
fi

cat > "$TMP/helper.py" <<'PYEOF'
import select, socket, ssl, struct, sys, threading
sys.path.insert(0, sys.argv[3])
from loopback import loopback_listener
full_port = 0
held = []
try:
    full = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    full.bind(("127.0.0.1", 0))
    full.listen(0)
    # Only Linux leaves a connect to a full queue hanging until the caller's
    # deadline; macOS resets it, and Windows fails it on its own (WSAETIMEDOUT)
    # well before, so the plain connect-timeout case runs on Linux only.
    if not sys.platform.startswith("linux"):
        raise OSError("not linux")
    # Fill the accept queue: a connect still pending after 0.3 s means the
    # kernel now drops SYNs for this listener; a reset means it never will.
    for _ in range(256):
        c = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        c.setblocking(False)
        held.append(c)
        if c.connect_ex(full.getsockname()) not in (0, 115, 36, 10035):
            break
        _, w, _ = select.select([], [c], [], 0.3)
        if not w:
            full_port = full.getsockname()[1]
            break
        if c.getsockopt(socket.SOL_SOCKET, socket.SO_ERROR) != 0:
            break
except OSError:
    full_port = 0
v6_port = 0
try:
    v6 = socket.socket(socket.AF_INET6, socket.SOCK_STREAM)
    v6.bind(("::1", 0))
    v6.listen(8)
    v6_port = v6.getsockname()[1]
    def serve():
        while True:
            try:
                s, _ = v6.accept()
            except OSError:
                return
            try:
                with s:
                    data = b""
                    while b"\r\n\r\n" not in data:
                        d = s.recv(4096)
                        if not d:
                            break
                        data += d
                    host = b""
                    for ln in data.split(b"\r\n"):
                        if ln.lower().startswith(b"host:"):
                            host = ln[5:].strip()
                    body = b"ipv6-ok " + host
                    s.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: %d\r\nConnection: close\r\n\r\n" % len(body) + body)
            except OSError:
                pass  # A port probe can disconnect without sending a request.
    threading.Thread(target=serve, daemon=True).start()
except OSError:
    v6_port = 0
# Keep the interrupted response alive until the client has received the head
# and prefix. A separate request releases it without mixing bytes into the
# response under test.
tls_context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
tls_context.load_cert_chain(sys.argv[1], sys.argv[2])
tls_listener = loopback_listener(8, [])
release = threading.Event()
upload_done = threading.Event()

def serve_tls_client(sock):
    with sock:
        sock.settimeout(5)
        try:
            stream = tls_context.wrap_socket(sock, server_side=True)
        except (ssl.SSLError, OSError):  # hostname verification test
            return
        with stream:
            request = b""
            try:
                while b"\r\n\r\n" not in request:
                    chunk = stream.recv(4096)
                    if not chunk:
                        return
                    request += chunk
            except (ssl.SSLError, OSError):
                return
            first, *headers = request.split(b"\r\n")
            headers = dict((k.lower(), v.strip()) for k, v in
                           (h.split(b":", 1) for h in headers if b":" in h))
            if first.split()[1] == b"/release":
                release.set()
                stream.sendall(b"HTTP/1.1 204 No Content\r\nContent-Length: 0\r\n\r\n")
            elif first.split()[1] == b"/release-upload":
                upload_done.set()
                stream.sendall(b"HTTP/1.1 204 No Content\r\nContent-Length: 0\r\n\r\n")
            elif first.split()[1] == b"/slow-upload":
                # Hold open without draining the >64 KiB body so the client's
                # tls_write_bytes hits the refreshed remaining timeout.
                upload_done.wait(3)
            elif headers.get(b"range") == b"bytes=11-" and headers.get(b"if-range") == b'"resume"':
                stream.sendall(b"HTTP/1.1 206 Partial Content\r\nContent-Length: 11\r\n"
                               b'Content-Range: bytes 11-21/22\r\nETag: "resume"\r\n\r\nsecond-half')
            elif b"range" not in headers:
                stream.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 22\r\n"
                               b'ETag: "resume"\r\n\r\nfirst-half:')
                if not release.wait(5):
                    raise RuntimeError("client never consumed the TLS prefix")
                # Network.framework can hide a bare FIN. Force a reset there;
                # Linux tests a record-boundary FIN without close_notify.
                if sys.platform == "darwin" or sys.platform == "win32":
                    linger = struct.pack("HH" if sys.platform == "win32" else "ii", 1, 0)
                    stream.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, linger)
            else:
                stream.sendall(b"HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\n\r\n")

def serve_tls():
    while True:
        sock, _ = tls_listener.accept()
        threading.Thread(target=serve_tls_client, args=(sock,), daemon=True).start()

threading.Thread(target=serve_tls, daemon=True).start()

# The driver connects to `ctl` once the client is done; only a driver that
# died waits out this timeout.
ctl = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
ctl.bind(("127.0.0.1", 0))
ctl.listen(1)
ctl.settimeout(300)
print("%d %d %d %d" % (full_port, v6_port, tls_listener.getsockname()[1], ctl.getsockname()[1]), flush=True)
try:
    ctl.accept()
except OSError:
    sys.exit(1)
PYEOF

T0=$("$PYTHON" -c 'import time; print(int(time.time()*1000))')
{ "$PYTHON" "$TMP/helper.py" "$TMP/cert.pem" "$TMP/key.pem" "$HERE/../../tls/e2e"; echo $? > "$TMP/helper.rc"; } | {
  if read -r FULL_PORT V6_PORT TLS_PORT CTL_PORT && [ -n "${CTL_PORT:-}" ]; then
    FULL_PORT="$(printf '%s' "$FULL_PORT" | tr -d '\r')"
    V6_PORT="$(printf '%s' "$V6_PORT" | tr -d '\r')"
    TLS_PORT="$(printf '%s' "$TLS_PORT" | tr -d '\r')"
    CTL_PORT="$(printf '%s' "$CTL_PORT" | tr -d '\r')"
    [ "$FULL_PORT" = 0 ] && echo "std/fetch e2e: no SYN-dropping full listener here, plain connect-timeout case skipped" >&2
    [ "$V6_PORT" = 0 ] && echo "std/fetch e2e: no IPv6 loopback, [::1] case skipped" >&2
    set +e
    # FETCH_E2E_KEEP_GOING: report every failed check, not only the first.
    FETCH_E2E_KEEP_GOING=1 FETCH_E2E_FULL_PORT="$FULL_PORT" FETCH_E2E_V6_PORT="$V6_PORT" FETCH_E2E_DROP_TLS_PORT="$TLS_PORT" SSL_CERT_FILE="$CERT_ENV" \
      "$TMP/fetch_e2e" all "$TMP/cert.pem" "$TMP/key.pem" "$TMP/dl" > "$TMP/out.txt" 2> "$TMP/err.txt"
    echo $? > "$TMP/client.rc"
    set -e
    "$PYTHON" -c 'import socket, sys; socket.create_connection(("127.0.0.1", int(sys.argv[1]))).close()' "$CTL_PORT"
  else
    echo "FAIL: helper sockets did not start" >&2
  fi
  cat
}
T1=$("$PYTHON" -c 'import time; print(int(time.time()*1000))')
CLI_RC="$(cat "$TMP/client.rc" 2>/dev/null || echo missing)"
OUT="$(tr -d '\r' < "$TMP/out.txt" 2>/dev/null || true)"
if [ "$CLI_RC" != 0 ] || [ "$OUT" != "std_fetch_e2e ok" ]; then
  echo "FAIL: std/fetch e2e (rc=$CLI_RC)" >&2
  printf 'stdout:\n%s\n' "$OUT" >&2
  cat "$TMP/err.txt" >&2 2>/dev/null || true
  exit 1
fi
cat "$TMP/err.txt" >&2

# 100 MiB through fetch::download (Content-Length and chunked): peak RSS of the
# whole process (client and in-process server) must stay far below the body.
BIG=104857600
LIMIT_KB=65536
for MODE in cl chunked; do
  RES=$("$PYTHON" - "$TMP/fetch_e2e" "$TMP/dl" "$BIG" "$MODE" <<'PYEOF'
import subprocess, sys
out = subprocess.run([sys.argv[1], "big", sys.argv[2], sys.argv[3], sys.argv[4]], check=True,
                     capture_output=True, text=True).stdout.strip()
try:
    import resource
    rss = resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss
    if sys.platform == "darwin":
        rss //= 1024
except ImportError:
    rss = -1
print("%s|%d" % (out, rss))
PYEOF
)
  RES="$(printf '%s' "$RES" | tr -d '\r')"
  LINE=${RES%|*}
  RSS_KB=${RES##*|}
  case "$LINE" in
    "big ok $BIG bytes in "*) ;;
    *) echo "FAIL: 100 MiB $MODE download: $RES" >&2; exit 1 ;;
  esac
  if [ "$RSS_KB" -gt "$LIMIT_KB" ]; then
    echo "FAIL: 100 MiB $MODE download peak RSS ${RSS_KB} KiB > ${LIMIT_KB} KiB" >&2
    exit 1
  fi
  if [ "$RSS_KB" -lt 0 ]; then
    echo "std/fetch 100 MiB $MODE download: ${LINE#big ok $BIG bytes in } (no getrusage here, RSS not measured)"
  else
    echo "std/fetch 100 MiB $MODE download: ${LINE#big ok $BIG bytes in }, peak RSS ${RSS_KB} KiB"
  fi
done
# Darwin: verify CFNetwork proxy key literals match exported constants and that
# simulated iOS resolution (only HTTP* symbols exported) parses identically.
if [ "$(uname -s)" = Darwin ]; then
  cat > "$TMP/sysproxy_cfkeys_test.c" <<'CEOF'
#include <stdio.h>
#include "sysproxy.c"

typedef unsigned char (*SpEqual)(SpCFTypeRef, SpCFTypeRef);
typedef void *(*SpDictCreateMutable)(const void *, SpCFIndex, const void *, const void *);
typedef void (*SpDictSet)(void *, const void *, const void *);
typedef SpCFTypeRef (*SpNumberCreate)(const void *, SpCFIndex, const void *);
typedef void *(*SpArrayCreateMutable)(const void *, SpCFIndex, const void *);
typedef void (*SpArrayAppend)(void *, const void *);

static void *lookup_ios_only_http(void *h, const char *name) {
  for (int i = 0; i < K_HTTPS_ENABLE; i++) {
    if (strcmp(name, sp_key_names[i]) == 0) return sp_sym(h, name);
  }
  return NULL;
}

static void *lookup_none(void *h, const char *name) {
  (void)h;
  (void)name;
  return NULL;
}

static void must(int cond, const char *msg) {
  if (!cond) {
    fprintf(stderr, "FAIL: sysproxy cfkeys: %s\n", msg);
    exit(1);
  }
}

int main(void) {
  void *cf = dlopen("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation", RTLD_LAZY | RTLD_LOCAL);
  void *net = dlopen("/System/Library/Frameworks/CFNetwork.framework/CFNetwork", RTLD_LAZY | RTLD_LOCAL);
  must(cf && net, "dlopen CoreFoundation/CFNetwork");

  SpStringCreate str_create = NULL;
  SpEqual cf_equal = NULL;
  SpDictCreateMutable dict_create = NULL;
  SpDictSet dict_set = NULL;
  SpNumberCreate num_create = NULL;
  SpArrayCreateMutable arr_create = NULL;
  SpArrayAppend arr_append = NULL;
  *(void **)&str_create = sp_sym(cf, "CFStringCreateWithCString");
  *(void **)&cf_equal = sp_sym(cf, "CFEqual");
  *(void **)&dict_create = sp_sym(cf, "CFDictionaryCreateMutable");
  *(void **)&dict_set = sp_sym(cf, "CFDictionarySetValue");
  *(void **)&num_create = sp_sym(cf, "CFNumberCreate");
  *(void **)&arr_create = sp_sym(cf, "CFArrayCreateMutable");
  *(void **)&arr_append = sp_sym(cf, "CFArrayAppendValue");
  const void *key_cb = sp_sym(cf, "kCFTypeDictionaryKeyCallBacks");
  const void *val_cb = sp_sym(cf, "kCFTypeDictionaryValueCallBacks");
  const void *arr_cb = sp_sym(cf, "kCFTypeArrayCallBacks");
  must(str_create && cf_equal && dict_create && dict_set && num_create && arr_create && arr_append &&
           key_cb && val_cb && arr_cb,
       "dlsym CoreFoundation test helpers");

  sp_cf_load();
  must(sp_cf.ready == 1, "sp_cf_load ready");

  /* 1. Every literal suffix matches CFNetwork's exported constant via CFEqual. */
  SpCFTypeRef exported[K_COUNT];
  for (int i = 0; i < K_COUNT; i++) {
    SpCFTypeRef *sym = (SpCFTypeRef *)sp_sym(net, sp_key_names[i]);
    must(sym && *sym, "macOS exported key missing");
    exported[i] = *sym;
    SpCFTypeRef lit = str_create(NULL, sp_key_names[i] + SP_KEY_PREFIX_LEN, SP_CF_UTF8);
    must(lit != NULL, "CFStringCreateWithCString returned NULL");
    must(cf_equal(lit, exported[i]) != 0, sp_key_names[i]);
    sp_cf.release(lit);
  }

  /* 2. Build a CFDictionary keyed with the real exported constants covering all 11 keys. */
  void *dict = dict_create(NULL, 0, key_cb, val_cb);
  must(dict != NULL, "CFDictionaryCreateMutable");
  int32_t one = 1, p_http = 8080, p_https = 8443, p_socks = 1080;
  SpCFTypeRef v_one = num_create(NULL, SP_CF_NUMBER_SINT32, &one);
  SpCFTypeRef v_ph = num_create(NULL, SP_CF_NUMBER_SINT32, &p_http);
  SpCFTypeRef v_ps = num_create(NULL, SP_CF_NUMBER_SINT32, &p_https);
  SpCFTypeRef v_pk = num_create(NULL, SP_CF_NUMBER_SINT32, &p_socks);
  SpCFTypeRef v_hh = str_create(NULL, "http.example", SP_CF_UTF8);
  SpCFTypeRef v_hs = str_create(NULL, "https.example", SP_CF_UTF8);
  SpCFTypeRef v_hk = str_create(NULL, "socks.example", SP_CF_UTF8);
  SpCFTypeRef v_e1 = str_create(NULL, "*.local", SP_CF_UTF8);
  SpCFTypeRef v_e2 = str_create(NULL, "169.254/16", SP_CF_UTF8);
  void *ex = arr_create(NULL, 0, arr_cb);
  must(v_one && v_ph && v_ps && v_pk && v_hh && v_hs && v_hk && v_e1 && v_e2 && ex, "test CF values");
  arr_append(ex, v_e1);
  arr_append(ex, v_e2);
  dict_set(dict, exported[K_HTTP_ENABLE], v_one);
  dict_set(dict, exported[K_HTTP_PROXY], v_hh);
  dict_set(dict, exported[K_HTTP_PORT], v_ph);
  dict_set(dict, exported[K_HTTPS_ENABLE], v_one);
  dict_set(dict, exported[K_HTTPS_PROXY], v_hs);
  dict_set(dict, exported[K_HTTPS_PORT], v_ps);
  dict_set(dict, exported[K_SOCKS_ENABLE], v_one);
  dict_set(dict, exported[K_SOCKS_PROXY], v_hk);
  dict_set(dict, exported[K_SOCKS_PORT], v_pk);
  dict_set(dict, exported[K_EXCEPTIONS], ex);
  dict_set(dict, exported[K_EXCLUDE_SIMPLE], v_one);

  /* 3. Full-symbol resolution output. */
  sp_resolve_keys(sp_sym, net, str_create);
  for (int i = 0; i < K_COUNT; i++) {
    must(sp_cf.keys[i] == exported[i], "full path must reuse exported constant");
  }
  char *full = sp_settings_from_dict(dict);
  const char *want =
      "http=http.example:8080;https=https.example:8443;socks=socks.example:1080;\n"
      "<local>;*.local;169.254/16;";
  must(full && strcmp(full, want) == 0, full ? full : "full path returned NULL");

  /* 4. Simulated iOS: only first 3 HTTP* symbols exported; remaining 8 fall back. */
  sp_resolve_keys(lookup_ios_only_http, net, str_create);
  for (int i = 0; i < K_HTTPS_ENABLE; i++) {
    must(sp_cf.keys[i] == exported[i], "iOS HTTP* key must reuse exported constant");
  }
  for (int i = K_HTTPS_ENABLE; i < K_COUNT; i++) {
    must(sp_cf.keys[i] != NULL && cf_equal(sp_cf.keys[i], exported[i]) != 0,
         "iOS fallback key must equal exported constant");
  }
  char *ios = sp_settings_from_dict(dict);
  must(ios && strcmp(ios, full) == 0, ios ? ios : "iOS path returned NULL");
  for (int i = K_HTTPS_ENABLE; i < K_COUNT; i++) sp_cf.release(sp_cf.keys[i]);

  /* 5. NULL keys: sp_get() safely returns NULL without crashing. */
  sp_resolve_keys(lookup_none, net, NULL);
  for (int i = 0; i < K_COUNT; i++) {
    must(sp_cf.keys[i] == NULL, "expected NULL key without str_create");
    must(sp_get(dict, i, sp_cf.string_type_id) == NULL, "sp_get must return NULL for NULL key");
  }
  char *empty = sp_settings_from_dict(dict);
  must(empty == NULL, "all-NULL keys must return NULL");

  free(full);
  free(ios);
  sp_cf.release(v_one);
  sp_cf.release(v_ph);
  sp_cf.release(v_ps);
  sp_cf.release(v_pk);
  sp_cf.release(v_hh);
  sp_cf.release(v_hs);
  sp_cf.release(v_hk);
  sp_cf.release(v_e1);
  sp_cf.release(v_e2);
  sp_cf.release(ex);
  sp_cf.release(dict);
  printf("std/fetch sysproxy cfkeys: ok (11 constants matched, iOS fallback == full, NULL keys safe)\n");
  return 0;
}
CEOF
  "${CC:-cc}" -std=c11 -Wall -Wextra -Werror -I"$HERE/../csrc" "$TMP/sysproxy_cfkeys_test.c" -ldl -o "$TMP/sysproxy_cfkeys_test"
  "$TMP/sysproxy_cfkeys_test"
fi
# Code-size gate: the optional paths stay out of programs that never turn them
# on, and fetch stays within its budget (macOS / Linux; budgets per format).
case "$(uname -s)" in
  MINGW* | MSYS* | CYGWIN*) echo "SKIP: std/fetch size gate (budgets are for macOS and Linux; the Windows job has no time to spare)" ;;
  *) python3 "$HERE/../size/check_size.py" "$PIONC" || { echo "FAIL: std/fetch size gate" >&2; exit 1; } ;;
esac
echo "[PASS] std/fetch e2e (bodies, headers, redirects, timeouts, proxies, CONNECT, injection, malformed, streaming, downloads; main run $((T1 - T0)) ms)"
