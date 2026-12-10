#!/bin/sh
# std/fetch end to end over loopback. Every HTTP server runs inside the test
# process (origin, second origin, forward proxy with CONNECT, TLS origin,
# silent socket): bodies, headers, redirects, timeouts, proxies, header
# injection, malformed responses, streaming and downloads; then 100 MiB
# downloads whose peak RSS must stay bounded.
#
#   [PYTHON=python3] sh std/fetch/e2e/run_e2e.sh <pionc>
#
# A small Python helper only provides sockets the runtime cannot make: an
# IPv6 [::1] origin and, on Linux only, a listener whose accept queue is full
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
import select, socket, sys, threading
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
            s.close()
    threading.Thread(target=serve, daemon=True).start()
except OSError:
    v6_port = 0
# The driver connects to `ctl` once the client is done; only a driver that
# died waits out this timeout.
ctl = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
ctl.bind(("127.0.0.1", 0))
ctl.listen(1)
ctl.settimeout(300)
print("%d %d %d" % (full_port, v6_port, ctl.getsockname()[1]), flush=True)
try:
    ctl.accept()
except OSError:
    sys.exit(1)
PYEOF

T0=$("$PYTHON" -c 'import time; print(int(time.time()*1000))')
{ "$PYTHON" "$TMP/helper.py"; echo $? > "$TMP/helper.rc"; } | {
  if read -r FULL_PORT V6_PORT CTL_PORT && [ -n "${CTL_PORT:-}" ]; then
    FULL_PORT="$(printf '%s' "$FULL_PORT" | tr -d '\r')"
    V6_PORT="$(printf '%s' "$V6_PORT" | tr -d '\r')"
    CTL_PORT="$(printf '%s' "$CTL_PORT" | tr -d '\r')"
    [ "$FULL_PORT" = 0 ] && echo "std/fetch e2e: no SYN-dropping full listener here, plain connect-timeout case skipped" >&2
    [ "$V6_PORT" = 0 ] && echo "std/fetch e2e: no IPv6 loopback, [::1] case skipped" >&2
    set +e
    # FETCH_E2E_KEEP_GOING: report every failed check, not only the first.
    FETCH_E2E_KEEP_GOING=1 FETCH_E2E_FULL_PORT="$FULL_PORT" FETCH_E2E_V6_PORT="$V6_PORT" SSL_CERT_FILE="$CERT_ENV" \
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
# Code-size gate: the optional paths stay out of programs that never turn them
# on, and fetch stays within its budget (macOS / Linux; budgets per format).
case "$(uname -s)" in
  MINGW* | MSYS* | CYGWIN*) echo "SKIP: std/fetch size gate (budgets are for macOS and Linux; the Windows job has no time to spare)" ;;
  *) python3 "$HERE/../size/check_size.py" "$PIONC" || { echo "FAIL: std/fetch size gate" >&2; exit 1; } ;;
esac
echo "[PASS] std/fetch e2e (bodies, headers, redirects, timeouts, proxies, CONNECT, injection, malformed, streaming, downloads; main run $((T1 - T0)) ms)"
