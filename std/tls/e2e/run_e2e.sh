#!/bin/sh
# Real TLS 1.3 and TLS 1.2 handshakes of std/tls against a local Python
# `ssl.SSLContext` HTTPS server with a throw-away self-signed `localhost`
# certificate. The server prints its ephemeral port as its first line into a
# pipe the client side reads (no sleeps; a server that dies early ends the pipe
# and fails the run). The client trusts the certificate through SSL_CERT_FILE.
#
#   [PYTHON=python3] [TLS_VERSIONS="1.3 1.2"] sh std/tls/e2e/run_e2e.sh <pionc>
#
# TLS_VERSIONS lists the server's maximum protocol per round; when unset, it
# auto-detects Python `ssl.HAS_TLSv1_3` ("1.3 1.2" if supported, else "1.2").
set -eu
PIONC="$1"
PYTHON="${PYTHON:-python3}"
if [ -z "${TLS_VERSIONS:-}" ]; then
  _tls_probe="$("$PYTHON" -c 'import ssl; print("1.3 1.2" if ssl.HAS_TLSv1_3 else "1.2"); print("server: " + ssl.OPENSSL_VERSION)' 2>/dev/null || true)"
  _cr="$(printf '\r')"
  TLS_VERSIONS="${_tls_probe%%
*}"
  TLS_VERSIONS="${TLS_VERSIONS%"$_cr"}"
  SERVER_OPENSSL="${_tls_probe#*
}"
  SERVER_OPENSSL="${SERVER_OPENSSL%"$_cr"}"
  if [ "$TLS_VERSIONS" = "1.2" ] && [ "${GITHUB_ACTIONS:-}" = true ]; then
    echo "FAIL: $PYTHON has no TLS 1.3, so CI would only test TLS 1.2" >&2
    exit 1
  elif [ -z "$TLS_VERSIONS" ]; then
    if [ "${GITHUB_ACTIONS:-}" = true ]; then
      echo "FAIL: $PYTHON failed to import ssl" >&2
      exit 1
    fi
    TLS_VERSIONS="1.2"
  fi
fi
HERE="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
TMP="$(mktemp -d)"
pending=
cleanup() {
  trap '' HUP INT TERM
  for entry in $pending; do
    kill "${entry%%:*}" 2>/dev/null || :
  done
  for entry in $pending; do
    wait "${entry%%:*}" 2>/dev/null || :
  done
  rm -rf "$TMP"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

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
"$PIONC" build -o "$TMP/tls_e2e" "$HERE"

cp "$HERE/loopback.py" "$TMP/loopback.py"
cat > "$TMP/server.py" <<'PYEOF'
import json, os, socket, ssl, sys, threading, time
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from loopback import loopback_listener
cert, key, maxver, count = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4])
# MSYS2 can terminate native Python without running its signal handler.
# The supervisor alone holds the write end until the server has exited.
def watch_parent():
    if not os.read(0, 1):
        os._exit(1)
threading.Thread(target=watch_parent, daemon=True).start()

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
# Loopback only; on Windows also ::1, so "localhost" connects at once (loopback.py).
srv = loopback_listener(8, [(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)])
# Only a failure path waits this long: a client that died early sends no more
# connections, and the server must not block the run forever.
srv.settimeout(60)
stall_srv = loopback_listener(8, [
    (socket.SOL_SOCKET, socket.SO_REUSEADDR, 1),
    (socket.SOL_SOCKET, socket.SO_RCVBUF, 4096),
    (socket.IPPROTO_TCP, socket.TCP_NODELAY, 1),
])
stall_srv.settimeout(60)
stall_workers = []
def drain_slow(s):
    try:
        s.settimeout(5.0)
        while True:
            got = 0
            while got < 65536:
                chunk = s.recv(65536 - got)
                if not chunk:
                    return
                got += len(chunk)
            time.sleep(0.006)
    except (ssl.SSLError, OSError):
        pass
    finally:
        try:
            s.close()
        except OSError:
            pass
def serve_stall():
    for _ in range(5):
        try:
            c, _ = stall_srv.accept()
        except OSError:
            break
        try:
            c.settimeout(10)
            c.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            s = ctx.wrap_socket(c, server_side=True)
            wt = threading.Thread(target=drain_slow, args=(s,), daemon=True)
            wt.start()
            stall_workers.append(wt)
        except (ssl.SSLError, OSError):
            try:
                c.close()
            except OSError:
                pass
stall_t = threading.Thread(target=serve_stall, daemon=True)
stall_t.start()
print("%d %d" % (srv.getsockname()[1], stall_srv.getsockname()[1]), flush=True)
handshake_failures = 0
badchunk_waited = False
for _ in range(count):
    try:
        raw, _ = srv.accept()
    except socket.timeout:
        print("server: no further client connection", flush=True)
        sys.exit(1)
    raw.settimeout(None)
    seen["sni"] = ""
    try:
        s = ctx.wrap_socket(raw, server_side=True)
    except (ssl.SSLError, OSError) as e:
        handshake_failures += 1
        print("server: handshake refused by client: %s" % e, flush=True)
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
        handshake_failures += 1
        print("server: client closed before request (post-handshake verify refusal)", flush=True)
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
    while len(body) < clen:
        body += s.recv(65536)
    if path == "/gate":
        # Block until client explicitly releases after observing Timeout (zero sleep race).
        buf = b""
        while b"\n" not in buf:
            ch = s.recv(64)
            if not ch:
                break
            buf += ch
        out = b"gated-ok"
        s.sendall(b"HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: %d\r\nConnection: close\r\n\r\n" % len(out) + out)
        # Send TLS close_notify while keeping TCP open until client closes so client verifies sticky Eof.
        s.settimeout(0.05)
        try:
            s.unwrap()
        except (ssl.SSLError, OSError):
            pass
        socket.socket.settimeout(s, 3.0)
        try:
            while socket.socket.recv(s, 64):
                pass
        except OSError:
            pass
        s.close()
        continue
    if path == "/chunked":
        s.sendall(b"HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n")
        # 32 x 1024-byte chunks each containing blank lines (\r\n\r\n) to exercise O(N) streaming framing.
        unit = b"abcd\r\n\r\n" * 128
        hdr = ("%x\r\n" % len(unit)).encode()
        for _ in range(32):
            s.sendall(hdr + unit + b"\r\n")
        s.sendall(b"0\r\nX-Trailer: ok\r\n\r\n")
        try:
            s.unwrap()
        except (ssl.SSLError, OSError):
            pass
        s.close()
        continue
    if path == "/trunc":
        # Send a truncated raw TLS record header + 5 bytes and close TCP without close_notify.
        try:
            socket.socket.sendall(s, b"\x17\x03\x03\x00\x20\xaa\xaa\xaa\xaa\xaa")
        except OSError:
            pass
        socket.socket.close(s)
        continue
    if path == "/badchunk":
        # Send malformed chunked response and keep TCP open 4s: client must close first
        # without waiting for server EOF (socket.timeout means client waited for EOF).
        try:
            s.sendall(b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nzz\r\n")
            s.settimeout(4.0)
            while s.recv(64):
                pass
        except socket.timeout:
            badchunk_waited = True
            print("server: /badchunk client waited for EOF!", flush=True)
        except (ssl.SSLError, OSError):
            pass
        s.close()
        continue
    if path == "/stream":
        # Continuous 512 KiB stream to verify TlsWaker is never starved by inbound data
        # and drops zero bytes across a mid-stream Woken interruption.
        chunk_s = b"0123456789abcdef" * 256  # 4096 B
        total_s = len(chunk_s) * 128
        s.sendall(b"HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: %d\r\nConnection: close\r\n\r\n" % total_s)
        try:
            for _ in range(128):
                s.sendall(chunk_s)
            s.unwrap()
        except (ssl.SSLError, OSError):
            pass
        s.close()
        continue
    if path == "/echo" and method == "POST":
        out = body
    else:
        out = json.dumps({"version": s.version(), "sni": seen["sni"], "cipher": s.cipher()[0], "alpn": s.selected_alpn_protocol() or "", "reused": "1" if s.session_reused else "0"}).encode()
    s.sendall(b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n" % len(out) + out)
    try:
        s.unwrap()
    except (ssl.SSLError, OSError):
        pass
    s.close()
stall_t.join(timeout=2)
for wt in stall_workers:
    wt.join(timeout=2)
try:
    stall_srv.close()
except OSError:
    pass
print("server: done, handshake_failures=%d badchunk_waited=%s" % (handshake_failures, badchunk_waited), flush=True)
sys.exit(0 if (handshake_failures == 2 and not badchunk_waited) else 1)
PYEOF

if [ -n "${SERVER_OPENSSL:-}" ]; then
  echo "$SERVER_OPENSSL"
else
  echo "server: $("$PYTHON" -c 'import ssl; print(ssl.OPENSSL_VERSION)')"
fi
CERT_ENV_VAL="$TMP/cert.pem"
if command -v cygpath >/dev/null 2>&1; then
  CERT_ENV_VAL="$(cygpath -w "$TMP/cert.pem")"
fi
# Use Python's pipes on Windows as well as Unix. One process owns both
# children, including the case where the client fails before its first dial.
cat > "$TMP/round.py" <<'PYEOF'
import os, signal, subprocess, sys

# Defer cancellation until Popen has returned a handle we can reap.
starting = True
cancelled = False
def interrupted(signum, frame):
    global cancelled
    if starting:
        cancelled = True
    else:
        raise SystemExit(1)

root = os.path.dirname(os.path.abspath(__file__))
cert = os.path.join(root, "cert.pem")
cert_env, version, client = sys.argv[1], sys.argv[2], sys.argv[3:]
env = os.environ.copy()
env["SIMCTL_CHILD_SSL_CERT_FILE" if client[0] == "xcrun" else "SSL_CERT_FILE"] = cert_env
server = child = None
signals = [signal.SIGINT, signal.SIGTERM]
if hasattr(signal, "SIGHUP"):
    signals.append(signal.SIGHUP)
for sig in signals:
    signal.signal(sig, interrupted)
try:
    server = subprocess.Popen([sys.executable, "-B", os.path.join(root, "server.py"),
                               cert, os.path.join(root, "key.pem"), version, "16"],
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE)
    starting = False
    if cancelled:
        sys.exit(1)
    ports = server.stdout.readline().decode().split()
    if len(ports) != 2:
        sys.exit("FAIL: server did not report a port")
    starting = True
    child = subprocess.Popen(client + [ports[0], "TLSv" + version, ports[1]], env=env)
    starting = False
    if cancelled:
        sys.exit(1)
    if child.wait() and server.poll() is None:
        server.terminate()
    sys.stdout.buffer.write(server.stdout.read())
    server.wait()
    if child.returncode or server.returncode:
        sys.exit("FAIL: std/tls e2e against TLS %s server (client rc=%s, server rc=%s)" %
                 (version, child.returncode, server.returncode))
finally:
    for sig in signals:
        signal.signal(sig, signal.SIG_IGN)
    for proc in (child, server):
        if proc is not None and proc.poll() is None:
            proc.kill()
            proc.wait()
PYEOF

round() {
  # The group shell waits on a known PID so a signal interrupts wait even
  # while the server is blocked in accept.
  cancelled=0
  trap 'cancelled=1' HUP INT TERM
  "$PYTHON" "$TMP/round.py" "$CERT_ENV_VAL" "$@" &
  round_pid=$!
  trap 'stop_round' HUP INT TERM
  if [ "$cancelled" = 1 ]; then stop_round; fi
  wait "$round_pid"
  trap 'exit 1' HUP INT TERM
}

stop_round() {
  trap '' HUP INT TERM
  kill "$round_pid" 2>/dev/null || :
  wait "$round_pid" || :
  exit 1
}

host_round() {
  echo "=== std/tls e2e: server max TLS $1 ==="
  round "$1" "$TMP/tls_e2e"
}

coexist() {
# Regression test: std/tls and std/http must not transitively pull in std/json.
# Verify directly via PION_CAS_TRACE on standalone consumers of std/tls and std/http
# (no `json` package compiled/loaded in the dependency graph), and confirm that
# depending on std/tls or std/http alongside an external `json` package checks
# cleanly without any split-identity diagnostic note.
# Inherit the outer PION_CACHE_DIR warmed by `pionc build -o "$TMP/tls_e2e"`
# above so std/tls and std/http hit cache; PION_CAS_TRACE still verifies
# `pkg=http ` is present and `pkg=json ` is absent for each standalone probe.
COEX="$work"
mkdir -p "$COEX/ext_json" "$COEX/app_tls" "$COEX/app_http" "$COEX/app_tls_only" "$COEX/app_http_only"
TLS_DIR="$(CDPATH= cd -- "$HERE/.." && pwd)"
HTTP_DIR="$(CDPATH= cd -- "$HERE/../../http" && pwd)"
if command -v cygpath >/dev/null 2>&1; then
  TLS_TOML_PATH="$(cygpath -m "$TLS_DIR")"
  HTTP_TOML_PATH="$(cygpath -m "$HTTP_DIR")"
else
  TLS_TOML_PATH="$TLS_DIR"
  HTTP_TOML_PATH="$HTTP_DIR"
fi
cat > "$COEX/app_tls_only/pion.toml" <<COEXEOF
[package]
name = "tls_no_json_probe"
version = "0.1.0"

[dependencies]
tls = { path = "$TLS_TOML_PATH" }
COEXEOF
cat > "$COEX/app_tls_only/main.pion" <<'COEXEOF'
import "tls"

fn main() -> Unit {
  let _ = tls::tls_version()
}
COEXEOF
cat > "$COEX/app_http_only/pion.toml" <<COEXEOF
[package]
name = "http_no_json_probe"
version = "0.1.0"

[dependencies]
http = { path = "$HTTP_TOML_PATH" }
COEXEOF
cat > "$COEX/app_http_only/main.pion" <<'COEXEOF'
import "http"

fn main() -> Unit {
  let _ = http::err_json(400, "x")
}
COEXEOF
for PKG in "$COEX/app_tls_only" "$COEX/app_http_only"; do
  TRACE="$(PION_CAS_TRACE=1 "$PIONC" build -o "$COEX/${PKG##*/}_bin" "$PKG" 2>&1)" || { echo "$TRACE" >&2; exit 1; }
  if ! printf '%s' "$TRACE" | grep -q 'pkg=http '; then
    echo "FAIL: expected PION_CAS_TRACE to report pkg=http for $PKG: $TRACE" >&2
    exit 1
  fi
  if printf '%s' "$TRACE" | grep -q 'pkg=json '; then
    echo "FAIL: unexpected transitive std/json in dependency graph of $PKG: $TRACE" >&2
    exit 1
  fi
done
cat > "$COEX/ext_json/pion.toml" <<'COEXEOF'
[package]
name = "json"
version = "0.1.0"
COEXEOF
cat > "$COEX/ext_json/lib.pion" <<'COEXEOF'
pub struct Tag {
  x : Int
}

pub fn mk() -> Tag {
  Tag::{ x: 1 }
}
COEXEOF
cat > "$COEX/app_tls/pion.toml" <<COEXEOF
[package]
name = "tls_ext_json_coexist"
version = "0.1.0"

[dependencies]
tls = { path = "$TLS_TOML_PATH" }
json = { path = "../ext_json" }
COEXEOF
cat > "$COEX/app_tls/main.pion" <<'COEXEOF'
import "tls"
import "json"

fn main() -> Unit {
  let _ = tls::tls_version()
  let _ : Int = json::mk()
}
COEXEOF
cat > "$COEX/app_http/pion.toml" <<COEXEOF
[package]
name = "http_ext_json_coexist"
version = "0.1.0"

[dependencies]
http = { path = "$HTTP_TOML_PATH" }
json = { path = "../ext_json" }
COEXEOF
cat > "$COEX/app_http/main.pion" <<'COEXEOF'
import "http"
import "json"

fn main() -> Unit {
  let _ = http::err_json(400, "x")
  let _ : Int = json::mk()
}
COEXEOF
for PKG in "$COEX/app_tls" "$COEX/app_http"; do
  set +e
  OUT="$("$PIONC" check --json "$PKG" 2>&1)"
  RC=$?
  set -e
  if [ "$RC" = 0 ] || ! printf '%s' "$OUT" | grep -q 'E_TYPE_MISMATCH'; then
    echo "FAIL: expected E_TYPE_MISMATCH probe in $PKG, got rc=$RC: $OUT" >&2
    exit 1
  fi
  if printf '%s' "$OUT" | grep -q 'loaded from multiple sources'; then
    echo "FAIL: unexpected split-identity note for transitive std/json in $PKG: $OUT" >&2
    exit 1
  fi
done

}

checks() {
# Every public entry point that takes a peer host name runs the host check
# first, with tls_check_host's error, and reports a missing backend before
# connecting. The tables in main.pion (bad hosts) and probe/main.pion (backend
# unavailable, run by run_loader_e2e.sh) must name every `pub fn` of std/tls
# with a `host` parameter (tls_listen* take a bind address and have their own
# check), so a new entry point cannot skip either check.
for T in "$HERE/main.pion" "$HERE/probe/main.pion"; do
"$PYTHON" - "$HERE/../tls.pion" "$T" <<'PYEOF' || { echo "FAIL: std/tls entry table in $T out of date" >&2; exit 1; }
import re, sys
src = open(sys.argv[1]).read()
pub = {m.group(1) for m in re.finditer(r"pub fn ([a-z_]+)\(([^)]*)\)", src, re.S)
       if re.search(r"\bhost : String", m.group(2))} - {"tls_check_host", "tls_listen", "tls_listen_with_alpn"}
m = re.search(r"let entries = \[([^\]]*)\]", open(sys.argv[2]).read())
table = set(re.findall(r'"([a-z_]+)"', m.group(1))) if m else set()
if pub != table:
    sys.exit("public entry points with a host %s, table %s" % (sorted(pub), sorted(table)))
PYEOF
done
"$TMP/tls_e2e" badhosts || { echo "FAIL: std/tls bad host names" >&2; exit 1; }

# A handshake that cannot be sent (peer never reads, send buffer full) still
# ends at its deadline and leaves the fd to the caller.
"$TMP/tls_e2e" fullbuf || { echo "FAIL: std/tls wrap with a full send buffer" >&2; exit 1; }
"$TMP/tls_e2e" fdstate || { echo "FAIL: std/tls failed wrap changed the caller's socket" >&2; exit 1; }

# A refused port, once: the connect (std/dial outside Apple) and its error text.
"$TMP/tls_e2e" refused || { echo "FAIL: std/tls refused connect" >&2; exit 1; }

# Server immediate tls_close after writing 8 MiB must deliver all bytes to an
# OpenSSL client (with slow reads) without truncating queued TLS records, small
# closes must not stall, and close against a silent peer must stay bounded.
# Windows Schannel is client-only (tls_win.c: pion_tls_listen_ex returns
# unsupported), so skip RSA-2048 keygen and Python server startup while still
# verifying `tls_e2e serverclose` reports a negative port and exits 0.
case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*)
    _sc_rc=0
    _sc_err="$TMP/serverclose.err"
    _sc_out="$("$TMP/tls_e2e" serverclose "$TMP/cert.pem" "$TMP/key.pem" 0 2>"$_sc_err")" || _sc_rc=$?
    _sc_line="${_sc_out%%
*}"
    _sc_cr="$(printf '\r')"
    _sc_line="${_sc_line%"$_sc_cr"}"
    _sc_bad=1
    case "$_sc_line" in
      -[1-9]*)
        case "${_sc_line#-}" in
          *[!0-9]*) _sc_bad=1 ;;
          *) _sc_bad=0 ;;
        esac
        ;;
    esac
    if [ "$_sc_bad" -ne 0 ] || [ "$_sc_rc" -ne 0 ]; then
      echo "FAIL: std/tls serverclose unsupported check failed (rc=$_sc_rc, line='$_sc_line'): $(cat "$_sc_err" 2>/dev/null || true)" >&2
      exit 1
    fi
    echo "std/tls serverclose: skipped (no TLS server on this platform)"
    ;;
  *)
openssl req -x509 -newkey rsa:2048 -nodes -days 1 \
  -config "$TMP/req.cnf" \
  -keyout "$TMP/serverclose_key.pem" -out "$TMP/serverclose_cert.pem" 2>/dev/null
SSL_CERT_FILE="$TMP/serverclose_cert.pem" "$PYTHON" - "$TMP/tls_e2e" "$TMP/serverclose_cert.pem" "$TMP/serverclose_key.pem" <<'PYEOF' || { echo "FAIL: std/tls server immediate close tail integrity" >&2; exit 1; }
import socket, ssl, subprocess, sys, time
exe, cert, key = sys.argv[1:4]
count = 16
total = 8388608
proc = subprocess.Popen(
    [exe, "serverclose", cert, key, str(count)],
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
    text=True,
)
try:
    line = proc.stdout.readline().strip()
    if not line:
        err = proc.stderr.read()
        sys.exit(f"serverclose exited before printing port (err={err!r})")
    port = int(line)
    if port < 0:
        rc = proc.wait(timeout=10)
        if rc != 0:
            sys.exit(f"serverclose unsupported exit rc={rc}")
        print("std/tls serverclose: skipped (no TLS server on this platform)")
        sys.exit(0)
    ctx = ssl.create_default_context(cafile=cert)
    for i in range(count):
        raw = socket.create_connection(("127.0.0.1", port), timeout=5)
        with ctx.wrap_socket(raw, server_hostname="localhost", suppress_ragged_eofs=False) as s:
            s.settimeout(5)
            # Every other client sends a body that the server never reads.
            s.sendall(b"GET /big HTTP/1.1\r\nHost: localhost\r\n\r\n" + b"x" * (i % 2 * 65536))
            got = 0
            last_pause = 0
            while True:
                chunk = s.recv(65536)
                if not chunk:
                    break
                got += len(chunk)
                if got - last_pause >= 524288:
                    last_pause = got
                    time.sleep(0.0005)
            if got != total:
                sys.exit(f"serverclose iter {i}: got {got} of {total} bytes (short by {total - got})")
    # Fast-close loop: 16 small responses must complete without stalling.
    t_small = time.monotonic()
    for i in range(16):
        raw = socket.create_connection(("127.0.0.1", port), timeout=5)
        with ctx.wrap_socket(raw, server_hostname="localhost", suppress_ragged_eofs=False) as s:
            s.settimeout(5)
            s.sendall(b"GET /small HTTP/1.1\r\nHost: localhost\r\n\r\n")
            got = 0
            while True:
                chunk = s.recv(1024)
                if not chunk:
                    break
                got += len(chunk)
            if got != 16:
                sys.exit(f"serverclose small iter {i}: got {got} of 16 bytes")
    small_ms = (time.monotonic() - t_small) * 1000.0
    if small_ms >= 2000.0:
        sys.exit(f"serverclose 16x16B took {small_ms:.1f}ms (expected no stall)")
    # Silent peer: send request, hold socket open until server closes on its own.
    raw = socket.create_connection(("127.0.0.1", port), timeout=5)
    with ctx.wrap_socket(raw, server_hostname="localhost", suppress_ragged_eofs=False) as s:
        s.settimeout(5)
        s.sendall(b"GET /silent HTTP/1.1\r\nHost: localhost\r\n\r\n")
        rc = proc.wait(timeout=10)
    if rc != 0:
        sys.exit(f"serverclose failed rc={rc} stderr={proc.stderr.read()!r}")
    print(f"std/tls serverclose: {count}x8MiB slow-read immediate close ok; 16x16B={small_ms:.1f}ms; silent-peer close bounded")
finally:
    if proc.poll() is None:
        proc.kill()
        proc.wait(timeout=5)
PYEOF
    if [ "$(uname -s)" = Linux ]; then
      _cc="${CC:-cc}"
      cat > "$work/eagain_shim.c" <<'CEOF'
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <sys/socket.h>
#include <unistd.h>

static ssize_t (*g_real_write)(int, const void *, size_t);
static ssize_t (*g_real_send)(int, const void *, size_t, int);
static _Thread_local int g_remaining_eagain;
static _Thread_local int g_eagain_hits;

void pion_test_arm_eagain(int n) {
  g_remaining_eagain = n;
  g_eagain_hits = 0;
}

int pion_test_eagain_hits(void) {
  return g_eagain_hits;
}

static int should_inject_eagain(int fd, size_t count) {
  if (g_remaining_eagain <= 0 || count == 0) {
    return 0;
  }
  int fl = fcntl(fd, F_GETFL, 0);
  int type = 0;
  socklen_t tlen = sizeof(type);
  if (fl >= 0 && (fl & O_NONBLOCK) &&
      getsockopt(fd, SOL_SOCKET, SO_TYPE, &type, &tlen) == 0 &&
      type == SOCK_STREAM) {
    g_remaining_eagain--;
    g_eagain_hits++;
    errno = EAGAIN;
    return 1;
  }
  return 0;
}

ssize_t write(int fd, const void *buf, size_t count) {
  ssize_t (*fn)(int, const void *, size_t) = __atomic_load_n(&g_real_write, __ATOMIC_ACQUIRE);
  if (!fn) {
    fn = (ssize_t (*)(int, const void *, size_t))dlsym(RTLD_NEXT, "write");
    __atomic_store_n(&g_real_write, fn, __ATOMIC_RELEASE);
  }
  if (should_inject_eagain(fd, count)) {
    return -1;
  }
  return fn(fd, buf, count);
}

ssize_t send(int fd, const void *buf, size_t count, int flags) {
  ssize_t (*fn)(int, const void *, size_t, int) = __atomic_load_n(&g_real_send, __ATOMIC_ACQUIRE);
  if (!fn) {
    fn = (ssize_t (*)(int, const void *, size_t, int))dlsym(RTLD_NEXT, "send");
    __atomic_store_n(&g_real_send, fn, __ATOMIC_RELEASE);
  }
  if (should_inject_eagain(fd, count)) {
    return -1;
  }
  return fn(fd, buf, count, flags);
}
CEOF
      "$_cc" -std=c11 -Wall -Wextra -Werror -shared -fPIC -O1 "$work/eagain_shim.c" -ldl -o "$work/eagain_shim.so" || {
        echo "FAIL: std/tls close_notify WANT_WRITE shim compile failed" >&2
        exit 1
      }
      "$_cc" -std=c11 -Wall -Wextra -Werror -shared -fPIC -O1 -pthread \
        -I"$HERE/../../ioerr/csrc" "$HERE/../csrc/tls_openssl.c" -ldl -o "$work/tls_openssl_test.so" || {
        echo "FAIL: std/tls tls_openssl.c compile failed" >&2
        exit 1
      }
      _lp="$work/eagain_shim.so"
      if [ -n "${LD_PRELOAD:-}" ]; then
        _lp="$_lp:$LD_PRELOAD"
      fi
      LD_PRELOAD="$_lp" "$PYTHON" - "$work/eagain_shim.so" "$work/tls_openssl_test.so" \
        "$TMP/serverclose_cert.pem" "$TMP/serverclose_key.pem" "$TLS_VERSIONS" <<'PYEOF' || { echo "FAIL: std/tls close_notify WANT_WRITE retry regression" >&2; exit 1; }
import ctypes, socket, ssl, sys, threading, time
shim_path, so_path, cert_path, key_path, vers_str = sys.argv[1:6]
shim = ctypes.CDLL(shim_path)
shim.pion_test_arm_eagain.argtypes = [ctypes.c_int]
shim.pion_test_arm_eagain.restype = None
shim.pion_test_eagain_hits.argtypes = []
shim.pion_test_eagain_hits.restype = ctypes.c_int
lib = ctypes.CDLL(so_path)
lib.pion_tls_listen_ex.argtypes = [
    ctypes.c_char_p, ctypes.c_int32, ctypes.c_char_p, ctypes.c_char_p, ctypes.c_char_p,
    ctypes.POINTER(ctypes.c_int32), ctypes.POINTER(ctypes.c_int32), ctypes.c_char_p, ctypes.c_int32,
]
lib.pion_tls_listen_ex.restype = ctypes.c_int64
lib.pion_tls_accept.argtypes = [
    ctypes.c_int64, ctypes.POINTER(ctypes.c_int32), ctypes.c_char_p, ctypes.c_int32, ctypes.c_char_p, ctypes.c_int32,
]
lib.pion_tls_accept.restype = ctypes.c_void_p
lib.pion_tls_write_ex.argtypes = [
    ctypes.c_void_p, ctypes.c_char_p, ctypes.c_int32, ctypes.c_int32, ctypes.c_char_p, ctypes.c_int32,
]
lib.pion_tls_write_ex.restype = ctypes.c_int32
lib.pion_tls_close.argtypes = [ctypes.c_void_p]
lib.pion_tls_close.restype = None
lib.pion_tls_listener_close.argtypes = [ctypes.c_int64]
lib.pion_tls_listener_close.restype = None

lfd, lport = ctypes.c_int32(-1), ctypes.c_int32(0)
err = ctypes.create_string_buffer(512)
lh = lib.pion_tls_listen_ex(b"127.0.0.1", 0, cert_path.encode(), key_path.encode(), None,
                            ctypes.byref(lfd), ctypes.byref(lport), err, 512)
if lh <= 0:
    sys.exit(f"pion_tls_listen_ex failed: {err.value!r}")
try:
    cases = []
    for v in vers_str.split():
        if v == "1.3":
            cases.append((ssl.TLSVersion.TLSv1_3, 1))
            cases.append((ssl.TLSVersion.TLSv1_3, 3))
        elif v == "1.2":
            cases.append((ssl.TLSVersion.TLSv1_2, 1))
    if not cases:
        sys.exit(f"no TLS versions to test: {vers_str!r}")
    payload = b"close-notify-want-write"
    for maxver, eagain_n in cases:
        res = {}
        def srv():
            try:
                cfd = ctypes.c_int32(-1)
                sni = ctypes.create_string_buffer(256)
                serr = ctypes.create_string_buffer(512)
                h = lib.pion_tls_accept(lh, ctypes.byref(cfd), sni, 256, serr, 512)
                if not h:
                    res["err"] = f"accept failed: {serr.value!r}"
                    return
                rc = lib.pion_tls_write_ex(h, payload, len(payload), 1000, serr, 512)
                if rc != len(payload):
                    lib.pion_tls_close(h)
                    res["err"] = f"write failed rc={rc}: {serr.value!r}"
                    return
                shim.pion_test_arm_eagain(eagain_n)
                t0 = time.monotonic()
                lib.pion_tls_close(h)
                res["close_ms"] = (time.monotonic() - t0) * 1000.0
                res["hits"] = shim.pion_test_eagain_hits()
                shim.pion_test_arm_eagain(0)
            except BaseException as exc:
                res["err"] = repr(exc)
        t = threading.Thread(target=srv)
        t.start()
        ctx = ssl.create_default_context(cafile=cert_path)
        ctx.maximum_version = maxver
        with socket.create_connection(("127.0.0.1", lport.value), timeout=5) as raw:
            with ctx.wrap_socket(raw, server_hostname="localhost", suppress_ragged_eofs=False) as s:
                s.settimeout(5)
                got = b""
                while True:
                    chunk = s.recv(1024)
                    if not chunk:
                        break
                    got += chunk
                neg = s.version()
        t.join(timeout=5)
        if t.is_alive():
            sys.exit(f"server thread hung for {maxver.name} eagain={eagain_n}")
        if "err" in res:
            sys.exit(f"{maxver.name} eagain={eagain_n}: {res['err']}")
        if res.get("hits") != eagain_n:
            sys.exit(f"{maxver.name} eagain={eagain_n}: expected {eagain_n} EAGAIN injections, got {res.get('hits')}")
        if got != payload:
            sys.exit(f"{maxver.name} eagain={eagain_n}: got {len(got)} of {len(payload)} bytes")
        if res["close_ms"] >= 2000.0:
            sys.exit(f"{maxver.name} eagain={eagain_n}: close took {res['close_ms']:.1f}ms")
        print(f"std/tls close_notify WANT_WRITE ({neg}, {eagain_n}x EAGAIN): ok ({res['close_ms']:.1f}ms)")
finally:
    lib.pion_tls_listener_close(lh)
PYEOF
    fi
    ;;
esac

# macOS: the frameworks are opened on first use, never linked (`csrc/tls_macos.c`):
# the only dynamic dependency is libSystem, and a framework table that cannot be
# completed makes every entry point fail with the same error, without leaks.
if [ "$(uname -s)" = Darwin ]; then
  "$PIONC" diag deps --allow /usr/lib/libSystem.B.dylib "$TMP/tls_e2e" > "$work/deps.txt" 2>&1 || {
    echo "FAIL: a std/tls program links more than libSystem on macOS:" >&2
    cat "$work/deps.txt" >&2
    exit 1
  }
  for SYM in nw_connection_create nw_parameters_set_prefer_no_proxy kSecAttrKeyType CFRelease _nw_parameters_configure_protocol_disable; do
    "$TMP/tls_e2e" loadfail $SYM || {
      echo "FAIL: std/tls macOS load failure ($SYM)" >&2
      exit 1
    }
  done
  "$TMP/tls_e2e" macresilience || {
    echo "FAIL: std/tls macOS waiting transient / prefer_no_proxy checks" >&2
    exit 1
  }
  echo "std/tls macOS: only libSystem linked; framework load failure handled (5 symbols: two functions, a data constant, a CoreFoundation function, a global block); waiting transient matrix and prefer_no_proxy ok"
fi

}

duplex() {
# A wrapped socket with both directions under load, a peer that ends its side
# and reads on, a peer that closes right after its last byte, and on macOS one
# that answers and closes while the client still sends (`duplex` in main.pion).
# The peer of `both` sends and receives on one non-blocking socket, so only the
# client can stall.
cat > "$work/peer.py" <<'PYEOF'
import os, select, socket, ssl, struct, subprocess, sys, time
exe, cert, key, cert_env = sys.argv[1:5]
piece = bytes((i * 31 + i // 251) % 256 for i in range(65521))
versions = [ssl.TLSVersion.TLSv1_3] * ssl.HAS_TLSv1_3 + [ssl.TLSVersion.TLSv1_2]
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.maximum_version = versions[0]
ctx.load_cert_chain(cert, key)
srv = socket.create_server(("127.0.0.1", 0))
srv.settimeout(30)
env = os.environ.copy()
env["SSL_CERT_FILE"] = cert_env

def settled(s):  # what the connection really runs, not what was asked for
    if s.version() != s.context.maximum_version.name.replace("_", "."):
        sys.exit("negotiated %s, not %s" % (s.version(), s.context.maximum_version.name))
    done.setdefault(s.version(), []).append(what)
done = {}

def check(b, got):
    at = got % len(piece)
    if b != (piece + piece)[at:at + len(b)]:
        sys.exit("wrong bytes from the client near offset %d" % got)
    return got + len(b)

def arrived(raw):  # waits until the client's system has everything
    SO_NWRITE = 0x1024
    t0 = time.monotonic()
    while raw.getsockopt(socket.SOL_SOCKET, SO_NWRITE):
        if time.monotonic() - t0 > 10:
            sys.exit("the client's system did not take the answer in 10 s")
        select.select([], [], [], 0.001)

def answer(raw, pieces, split=lambda data, end: [data + end], ctx=ctx, last=0):
    # Sends these pieces, their final `last` bytes in a record of their own, and
    # close_notify, divided by `split` into what arrives at once. Through memory:
    # close_notify goes out without looking for the client's, which would fail on
    # data that comes first.
    inp, out = ssl.MemoryBIO(), ssl.MemoryBIO()
    s = ctx.wrap_bio(inp, out, server_side=True)
    def run(f, *a):
        while True:
            try:
                return f(*a)
            except ssl.SSLWantReadError:
                if out.pending:
                    raw.sendall(out.read())
                b = raw.recv(65536)
                inp.write(b) if b else inp.write_eof()
    run(s.do_handshake)
    settled(s)
    data = piece * pieces
    s.write(data[:len(data) - last])
    if last:
        s.write(data[-last:])
    data = out.read()
    try:
        s.unwrap()
    except ssl.SSLError:  # close_notify is out: only the wait for the client's failed
        pass
    first, *more = split(data, out.read())
    raw.sendall(first)
    for part in more:
        arrived(raw)
        time.sleep(0.01)  # the client's relay reads the parts one by one
        raw.sendall(part)
    return s, run

def early(raw, child, mode, name, version, split, last=0):
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.maximum_version = version
    ctx.load_cert_chain(cert, key)
    answer(raw, 3, split, ctx, last)
    arrived(raw)
    if mode in ("cut", "torn") or last:  # a reset, never an orderly end
        raw.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
    raw.close()
    child.stdin.write(b"\n")
    child.stdin.flush()

def defer_case(raw, child, pieces, version, kind):
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.maximum_version = version
    ctx.load_cert_chain(cert, key)
    inp, out = ssl.MemoryBIO(), ssl.MemoryBIO()
    s = ctx.wrap_bio(inp, out, server_side=True)
    while True:
        try:
            s.do_handshake()
            break
        except ssl.SSLWantReadError:
            if out.pending:
                raw.sendall(out.read())
            b = raw.recv(65536)
            inp.write(b) if b else inp.write_eof()
    settled(s)
    s.write(piece * pieces)
    payload = out.read()
    if kind in ("lag_fin", "ready_fin"):
        try:
            s.unwrap()
        except ssl.SSLWantReadError:
            pass
        cn = out.read()
        if not cn:
            sys.exit("defer_case(%s): unwrap produced no close_notify bytes" % kind)
        payload += cn
        raw.settimeout(10)
        raw.sendall(payload)
        raw.shutdown(socket.SHUT_WR)
        if kind == "lag_fin":
            child.stdin.write(b"\n")
            child.stdin.flush()
        child.stdin.close()
        return
    elif kind == "fin_trunc":
        payload += b"\x17\x03\x03\x00\x20\xaa\xaa\xaa\xaa\xaa"
    raw.settimeout(10)
    raw.sendall(payload)
    arrived(raw)
    raw.shutdown(socket.SHUT_WR)
    child.stdin.close()

def half(raw, total):
    s, run = answer(raw, 1)
    raw.shutdown(socket.SHUT_WR)
    got = 0
    while got < total:
        b = run(s.read, 65536)
        if not b:
            sys.exit("client ended after %d of %d bytes" % (got, total))
        got = check(b, got)

def nwrite(sock):
    if sys.platform != "darwin":
        return -1
    try:
        return sock.getsockopt(socket.SOL_SOCKET, 0x1024)
    except OSError:
        return -1

def pump(s, total, recv_total, info=None):
    sent = got = 0
    try:
        while sent < total or got < recv_total:
            moved = False
            if got < recv_total:
                try:
                    b = s.recv(65536)
                    if not b:
                        sys.exit("client ended after %d of %d bytes" % (got, recv_total))
                    got = check(b, got)
                    moved = True
                except (ssl.SSLWantReadError, ssl.SSLWantWriteError):
                    pass
            if sent < total:
                try:
                    sent += s.send(memoryview(piece)[sent % len(piece):][:16384])
                    moved = True
                except (ssl.SSLWantReadError, ssl.SSLWantWriteError):
                    pass
            if not moved and not any(select.select([s] if got < recv_total else [], [s] if sent < total else [], [], 30)):
                sys.exit("stalled for 30 s: sent %d of %d, received %d of %d" % (sent, total, got, recv_total))
    finally:
        if info is not None:
            info["sent"] = sent
            info["got"] = got

def send_slow(s, total, child, info=None):
    sent = 0
    woke = False
    try:
        while sent < total:
            try:
                sent += s.send(memoryview(piece)[sent % len(piece):][:16384])
            except (ssl.SSLWantReadError, ssl.SSLWantWriteError) as e:
                rd, wr = ([s], []) if isinstance(e, ssl.SSLWantReadError) else ([], [s])
                if not woke and not any(select.select(rd, wr, [], 0.1)):
                    child.stdin.write(b"\n")
                    child.stdin.flush()
                    woke = True
                elif not any(select.select(rd, wr, [], 30)):
                    sys.exit("stalled for 30 s: sent %d of %d" % (sent, total))
    finally:
        if info is not None:
            info["sent"] = sent
            info["got"] = 0
    return woke

jobs = [
    ("both", int(os.environ.get("DUPLEX_PIECES", "1024"))),
    ("slow", int(os.environ.get("DUPLEX_SLOW_PIECES", "512"))),
    ("half", 256),
    ("close", 1),
    ("close", 256),
]
if sys.platform == "darwin":
    for version in versions:
        # The peer's close_notify makes the end clean although a reset follows,
        # in whatever parts it arrives: with the data before it, alone, or with
        # its header or its body divided.
        jobs += [(mode, 256, name, version, split) for mode, name, split in (
            ("early", "whole", lambda data, end: [data + end]),
            ("late", "whole", lambda data, end: [data + end]),
            ("late", "close_notify alone", lambda data, end: [data, end]),
            ("late", "its header divided", lambda data, end: [data + end[:3], end[3:]]),
            ("late", "its body divided", lambda data, end: [data + end[:9], end[9:]]),
            ("cut", "no close_notify", lambda data, end: [data]),
            ("cut", "half its header", lambda data, end: [data + end[:3]]),
            ("cut", "its last byte missing", lambda data, end: [data, end[:-1]]),
            ("torn", "half the answer", lambda data, end: [data[:len(data) // 2]]))]
    # A known limit, not what is wanted: in TLS 1.3 a record with 2 bytes of data
    # looks like a close_notify, so a reset right behind one is taken for a clean
    # end, as `late` expects. TLS 1.2 tells them apart.
    jobs += [(mode, 256, "2 bytes in the last record, no close_notify", version, lambda data, end: [data], 2)
             for version, mode in zip(versions, ("late", "cut") if ssl.HAS_TLSv1_3 else ("cut",))]
    # Deferred SHUT_WR regressions: (1) lagged client read after peer sends 1 piece
    # (fits loopback buffers) + close_notify + half-close FIN; (2) same arriving
    # after nw_connection_state_ready and before established=1; (3) clean FIN without
    # close_notify (whole or mid-record) must yield all bytes + Eof/UnexpectedEof
    # promptly (< 2 s).
    for version in versions:
        jobs += [
            ("lagfin", 1, "lagged close_notify+FIN", version, "lag_fin"),
            ("readyfin", 1, "ready before established close_notify+FIN", version, "ready_fin"),
            ("fineof", 3, "FIN without close_notify", version, "fin_nocn"),
            ("fineof", 3, "FIN truncated mid-record", version, "fin_trunc"),
        ]
for mode, pieces, *how in jobs:
    what = mode + (" (%s)" % how[0] if how else " %d" % pieces)
    t0 = time.monotonic()
    child = subprocess.Popen([exe, "duplex", str(srv.getsockname()[1]), mode, str(pieces)], env=env, stdin=subprocess.PIPE)
    lost = None
    info = None
    try:
        raw = srv.accept()[0]
        raw.settimeout(30)
        total = pieces * len(piece)
        try:
            if mode == "half":
                half(raw, total)
                child.stdin.close()
                child.wait(timeout=60)
                raw.close()
            elif how and isinstance(how[2], str):
                defer_case(raw, child, pieces, how[1], how[2])
            elif how:
                early(raw, child, mode, *how)
            else:
                info = {"ver": "", "cipher": None, "sent": 0, "got": 0, "nwrite_pre": -1, "nwrite_post": -1, "unwrap": "before_unwrap"}
                s = ctx.wrap_socket(raw, server_side=True)
                settled(s)
                info["ver"] = s.version()
                info["cipher"] = s.cipher()
                s.setblocking(False)
                woke = send_slow(s, total, child, info) if mode == "slow" else True
                if mode != "slow":
                    pump(s, total, total if mode == "both" else 0, info)
                info["nwrite_pre"] = nwrite(s)
                while True:  # sends close_notify; the client's is not waited for
                    try:
                        s.unwrap()
                        info["unwrap"] = "ok"
                    except ssl.SSLWantWriteError:
                        if select.select([], [s], [], 30)[1]:
                            continue
                        info["unwrap"] = "want_write_timeout"
                        sys.exit("no room for close_notify in 30 s")
                    except ssl.SSLWantReadError:
                        info["unwrap"] = "want_read"
                    break
                info["nwrite_post"] = nwrite(s)
                s.close()
                if not woke:
                    child.stdin.write(b"\n")
                    child.stdin.flush()
        except OSError as e:
            lost = e
            print("peer: %s: %s" % (what, e), flush=True)
            raw.close()
            child.stdin.close()
        if child.wait(timeout=60) or lost:
            if info is not None:
                print(
                    "peer diag: %s py=%s ssl=%s ver=%s cipher=%s sent=%d got=%d nwrite_pre=%d nwrite_post=%d unwrap=%s lost=%r"
                    % (what, sys.version.split()[0], ssl.OPENSSL_VERSION, info["ver"], info["cipher"],
                       info["sent"], info["got"], info["nwrite_pre"], info["nwrite_post"], info["unwrap"], lost),
                    flush=True)
            sys.exit("FAIL: std/tls duplex %s, %d bytes" % (what, total))
    finally:
        if child.poll() is None:
            child.kill()
            child.wait()
        try:
            raw.close()
        except Exception:
            pass
    print("std/tls duplex %s: %d bytes, %.2f s" % (what, total, time.monotonic() - t0), flush=True)
if sys.platform == "darwin":
    def recv_exact(sock, n):
        buf = bytearray()
        while len(buf) < n:
            b = sock.recv(n - len(buf))
            if not b:
                sys.exit("FAIL: std/tls hshalf: EOF reading ClientHello (%d/%d)" % (len(buf), n))
            buf.extend(b)
        return bytes(buf)

    def recv_client_hello(sock):
        hs = bytearray()
        hs_need = None
        while hs_need is None or len(hs) < hs_need:
            hdr = recv_exact(sock, 5)
            rtype, rlen = hdr[0], int.from_bytes(hdr[3:5], "big")
            if rtype != 22 or rlen == 0:
                sys.exit("FAIL: std/tls hshalf: unexpected TLS record type=%d len=%d" % (rtype, rlen))
            hs.extend(recv_exact(sock, rlen))
            if hs_need is None and len(hs) >= 4:
                if hs[0] != 1:
                    sys.exit("FAIL: std/tls hshalf: expected ClientHello (1), got %d" % hs[0])
                hs_need = 4 + int.from_bytes(hs[1:4], "big")

    # Handshake peer write half-close (keep read side open) must fail cleanly
    # without hanging (timeout_ms=0) or reporting timeout (timeout_ms=500), and
    # leave the caller's socket flags and write side usable.
    for tmo in (0, 500):
        t0 = time.monotonic()
        child = subprocess.Popen([exe, "hshalf", str(srv.getsockname()[1]), str(tmo)], env=env)
        raw = None
        try:
            raw = srv.accept()[0]
            raw.settimeout(5)
            recv_client_hello(raw)
            raw.shutdown(socket.SHUT_WR)
            tail = bytearray()
            while True:
                b = raw.recv(64)
                if not b:
                    break
                tail.extend(b)
            if child.wait(timeout=10) != 0:
                sys.exit("FAIL: std/tls hshalf timeout=%d" % tmo)
            if bytes(tail) != b"ok":
                sys.exit("FAIL: std/tls hshalf timeout=%d: expected b'ok', got %r" % (tmo, bytes(tail)))
        finally:
            if raw is not None:
                raw.close()
            if child.poll() is None:
                child.kill()
                child.wait()
        print("std/tls duplex hshalf timeout=%d: %.2f s" % (tmo, time.monotonic() - t0), flush=True)
for version, names in done.items():
    print("[SUMMARY] std/tls duplex ok, negotiated %s: %s" % (version, "; ".join(names)))
PYEOF
"$PYTHON" "$work/peer.py" "$TMP/tls_e2e" "$TMP/cert.pem" "$TMP/key.pem" "$CERT_ENV_VAL"
}

sendclose() {
# A client that closes right after its last write (`send_close` in main.pion):
# every byte arrives, then the clean end. Only a close that reached its limit, on
# a machine too busy to read in time, may cut the stream; on macOS none may. The
# close may wait 5 s here for a peer that reads, and none may take that long. A
# peer that never reads must not hold the close up either.
cat > "$work/peer.py" <<'PYEOF'
import os, socket, ssl, subprocess, sys, threading, time
exe, cert, key, cert_env = sys.argv[1:5]
piece = bytes((i * 31 + i // 251) % 256 for i in range(65521))
env = os.environ.copy()
env["SSL_CERT_FILE"] = cert_env

mac = sys.platform == "darwin"
windows = sys.platform in ("msys", "cygwin", "win32")

def run(version, way, pieces, count, reads, peer="", ciphers=None, at_once=1):
    # `peer`: "unread" sends 64 KB before the client writes, "slow" takes 0.5 ms
    # to read a record, "reply" does so and answers each with a byte, and
    # "refuse" reads a little, answers, ends its side and closes with the rest
    # unread, which resets the connection.
    unread = peer == "unread"
    total = pieces * len(piece) or 16
    what = "%s %s %d bytes%s%s" % (version.name, way, total, ", " + (peer or "never reads") if peer or not reads else "", ", " + ciphers if ciphers else "") + (", %d at once" % at_once if at_once > 1 else "")
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.maximum_version = version
    if ciphers:
        ctx.set_ciphers(ciphers)
    ctx.load_cert_chain(cert, key)
    want = piece * pieces or piece[:16]
    bad = {}
    # A Windows peer that sends once the client is gone (its session tickets, if
    # it is slow) is reset and loses what it has not read. Only a client that waits
    # for the peer's end avoids that, so there it says when it has sent everything.
    told = unread or windows
    refusals = []
    srv = socket.socket()
    if mac and peer != "refuse" or windows and not reads:
        # A small window keeps the end of the stream with the client when it closes.
        # Windows would otherwise widen it, and take in the rest unread.
        srv.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)
    srv.bind(("127.0.0.1", 0))
    srv.listen(8)
    srv.settimeout(30)
    child = children[what] = subprocess.Popen([exe, "sendclose", str(srv.getsockname()[1]), way, str(pieces), str(count // at_once), "unread" if told else "refuse" if peer == "refuse" else "read", str(at_once)], env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    def serve(i, raw):
        raw.settimeout(30)
        s = None
        got = bytearray()
        try:
            if peer == "reply":
                # OpenSSL 4 reads nothing more once a write to the socket failed,
                # although the rest is there. So it does not get the socket.
                inp, out = ssl.MemoryBIO(), ssl.MemoryBIO()
                s = ctx.wrap_bio(inp, out, server_side=True)
                def step(f, *args):
                    while True:
                        try:
                            result, done = f(*args), True
                        except ssl.SSLWantReadError:
                            done = False
                        try:
                            raw.sendall(out.read())
                        except OSError:  # the client is gone; what it sent is still read
                            pass
                        if done:
                            return result
                        b = raw.recv(65536)
                        inp.write(b) if b else inp.write_eof()
                step(s.do_handshake)
            else:
                s = ctx.wrap_socket(raw, server_side=True, suppress_ragged_eofs=False)
            if s.version() != version.name.replace("_", "."):
                failed.append("%s: negotiated %s" % (what, s.version()))
            if unread:
                s.sendall(piece)
            if told:
                child.stdin.write("\n")
                child.stdin.flush()
            if not reads:
                child.wait(timeout=30)
                s.close()
                return
            if peer == "refuse":
                s.recv(1)
                s.sendall(b"no")
                s.setblocking(False)
                try:
                    s.unwrap()  # sends close_notify; the client's is not waited for
                except ssl.SSLError:
                    pass
                # The client gets the answer and its end before the reset.
                until = time.monotonic() + 5
                while s.getsockopt(socket.SOL_SOCKET, 0x1024) > 0 and time.monotonic() < until:  # SO_NWRITE
                    time.sleep(0.0005)
                s.close()
                return
            while True:
                b = step(s.read, 65536) if peer == "reply" else s.recv(65536)
                if not b:
                    break
                got += b
                if peer in ("slow", "reply"):
                    time.sleep(0.0005)
                if peer == "reply":
                    step(s.write, b"k")
            end = "end"
        except OSError as e:
            end = str(e)
            if peer == "refuse":  # the client's end of it is what counts
                refusals.append(end)
                raw.close()
                return
        # Closing with data unread may reset the connection right after the
        # last byte: the end is then lost, but nothing before it.
        if not reads or got != want or end != "end" and peer not in ("unread", "reply"):
            bad[i] = ("%d of %d bytes%s, %s" % (len(got), total, "" if want.startswith(got) else " (wrong)", end))
        raw.close()
        if s and reads and peer != "reply":
            s.close()
    peers = []
    try:
        for i in range(count):
            raw = srv.accept()[0]
            if at_once == 1:
                serve(i, raw)
                if peer == "refuse":  # the reset is there
                    child.stdin.write("\n")
                    child.stdin.flush()
            else:
                peers.append(threading.Thread(target=serve, args=(i, raw)))
                peers[-1].start()
        for t in peers:
            t.join()
        out = child.communicate(timeout=30)[0].strip()
    except BaseException as e:
        # The connection that failed first says why, not the wait for the next one.
        child.kill()
        why = next(iter(bad.values()), None) or next(iter(refusals), "none")
        print("std/tls sendclose %s: %r; first failed connection: %s; the client said: %s" % (what, e, why, child.communicate()[0].strip()), flush=True)
        raise
    finally:
        srv.close()
    if not reads and out.endswith("limit: 0"):
        waited.add(way)
    late = [int(i) for line in out.splitlines() for i in line.rpartition("limit:")[2].split()] if child.returncode == 0 else []
    if mac and reads:  # with 5 s, a busy machine is no excuse
        bad.update((i, bad.get(i, "every byte, but the close") + " waited until the limit") for i in late)
    elif at_once == 1:
        for i in late:
            bad.pop(i, None)
    else:  # the order of the connections says nothing here, so only the number counts
        for i in list(bad)[:len(late)]:
            bad.pop(i)
    ok = not bad and child.returncode == 0
    lines.append("std/tls sendclose %s: %s%s%s" % (what, "ok" if ok else "FAIL", " %d of %d cut short, first: %s" % (len(bad), count, next(iter(bad.values()))) if bad else "", (", %d refusals went wrong, first: %s" % (len(refusals), refusals[0]) if refusals else "") + "; " + out.replace("\n", " | ")))
    failed.extend([] if ok else [what])

lines, failed, waited, children = [], [], set(), {}
work = []
# Only macOS connects by itself; elsewhere both ways are one.
ways = ("native", "wrap") if mac else ("wrap",)
versions = [ssl.TLSVersion.TLSv1_3] * ssl.HAS_TLSv1_3 + [ssl.TLSVersion.TLSv1_2]
newest = versions[0]
for version in versions:
    for way in ways:
        work += [(version, way, 0, 10, True), (version, way, 12, 10, True)]
# What the peer sent and nobody read must not cost it the end of the stream.
# (With TLS 1.3 its session tickets are unread in the groups above, too.)
work += [(newest, way, n, 10, True, "unread") for way in ways for n in (0, 12)]
if mac:
    # These closes take 50 to 150 ms, far from the limit. Side by side they leave
    # more often a moment in which TCP has nothing to send while the last records
    # are still above it; the peer's bytes keep coming in as the socket goes away;
    # and the records of a CBC suite do not tell how many bytes they hold.
    work += [(newest, "wrap", 12, 32, True, "slow", None, 8)]
    work += [(newest, way, 12, 16, True, "reply", None, 8) for way in ("native", "wrap")]
    # The client reads the answer to its end and closes once it is told that the
    # reset came, with part of what it wrote not acknowledged.
    work += [(version, "wrap", 4, 4, True, "refuse") for version in versions for _ in range(2)]
    work += [(ssl.TLSVersion.TLSv1_2, way, 12, 16, True, "slow", "ECDHE-ECDSA-AES128-SHA", 8) for way in ("native", "wrap")]
else:
    # No "reply" on Windows: a peer there that sends once the client is gone loses
    # what it received and has not read, whatever the client's close waited for.
    work += [(newest, "wrap", 16, 10, True, peer) for peer in (("slow",) if windows else ("slow", "reply"))]
# How much a peer that never reads takes before a write blocks depends on the
# system. The most that still fits leaves the close something to wait for, so
# one of these sizes reaches the limit.
fill = range(3, 11) if mac else (1, 2, 4, 16, 64)
for way in ways:
    work += [(newest, way, n, 1, False) for n in fill]
def guarded(job):
    try:
        run(*job)
    except BaseException as e:
        failed.append("%s: %r" % (job, e))
threads = [threading.Thread(target=guarded, args=(job,), daemon=True) for job in work]
t0 = time.monotonic()
for t in threads:
    t.start()
for t in threads:
    t.join(max(0, t0 + 40 - time.monotonic()))
print("\n".join(sorted(lines)))
stuck = [what for what, child in children.items() if child.poll() is None]
if stuck or any(t.is_alive() for t in threads):
    for what in stuck:
        children[what].kill()
    print("FAIL: std/tls sendclose: not done after 40 s: " + "; ".join(stuck + failed or ["peer"]), flush=True)
    os._exit(1)
failed += ["%s: no close waited for a peer that never reads" % w for w in ways if w not in waited]
if failed:
    sys.exit("FAIL: std/tls sendclose: " + "; ".join(failed))
for version in versions:  # `serve` checked what each connection negotiated
    names = dict.fromkeys("%s %s" % (way, peer[0] if peer else "%d pieces" % n if reads else "never reads") for v, way, n, _, reads, *peer in work if v == version)
    print("[SUMMARY] std/tls sendclose ok, negotiated %s: %s" % (version.name.replace("_", "."), "; ".join(names)))
print("std/tls sendclose: %d connections, %.2f s" % (sum(j[3] for j in work), time.monotonic() - t0))
PYEOF
"$PYTHON" "$work/peer.py" "$TMP/tls_e2e" "$TMP/cert.pem" "$TMP/key.pem" "$CERT_ENV_VAL"
}

lateclose() {
# macOS: closes that return before the peer has read everything (`late_close` in
# main.pion). A peer that then reads slowly, far longer than the close may take,
# gets every byte and the clean end: also when the process exits meanwhile, when it
# keeps sending, and when it takes long on a machine too busy to tell soon how much
# TCP has sent, or so little at a time that the sender probes its closed window.
# With more connections than the background takes, some are reset, and no close
# waits for that. A peer that never reads gets a reset, so that it cannot take a
# stream cut short for a complete one. If its system had room for the whole stream,
# it has that and the clean end: on a busy machine the close can return before it
# knows. Many peers that never read hold an exiting process up no longer than one
# does, and a signal or a panic ends the process at once.
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -config "$TMP/req.cnf" \
  -keyout "$work/key.pem" -out "$work/cert.pem" 2>/dev/null
cat > "$work/peer.py" <<'PYEOF'
import select, signal, socket, ssl, subprocess, sys, threading, time
exe, cert, key = sys.argv[1:]
piece = bytes((i * 31 + i // 251) % 256 for i in range(65521))
modes = {
    # stall_ms (0: all as shipped), max_waiting, answer_ms, then `stay`, `exit` or `panic`
    "reads slowly": ("0", "0", "0", "stay"),
    "reads slowly, process exits": ("0", "0", "0", "exit"),
    "reads slowly, one may wait": ("60000", "1", "0", "stay"),
    "reads slowly and sends": ("0", "0", "0", "stay"),
    "takes 3.5 s, busy system": ("20000", "256", "200", "stay"),
    # Its system holds hundreds of KB and takes nothing for 20 s and more.
    "takes 1000 bytes at a time": ("0", "0", "0", "stay"),
    "never reads": ("1000", "256", "0", "stay"),
    "never reads, busy system": ("5000", "256", "400", "stay"),
    "never reads, process exits": ("0", "0", "0", "exit"),
    "never reads, SIGINT": ("0", "0", "0", "stay"),
    "never reads, SIGTERM": ("0", "0", "0", "stay"),
    "never reads, panic": ("0", "0", "0", "panic"),
}
# How the process ends when `exit` does not run.
killed = {"never reads, SIGINT": signal.SIGINT, "never reads, SIGTERM": signal.SIGTERM, "never reads, panic": signal.SIGABRT}
signal.signal(signal.SIGINT, signal.SIG_DFL) # a shell's background jobs ignore it

def small(sock):
    # A small window keeps the end of the stream with the sender when it closes.
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)
    return sock

class Tls:
    """TLS over `raw` by hand: `ssl` itself may report a reset as an end."""
    def __init__(self, ctx, raw, server_side):
        self.raw, self.into, self.out = raw, ssl.MemoryBIO(), ssl.MemoryBIO()
        self.pace = None
        out = self.out
        self.obj = ctx.wrap_bio(self.into, out, server_side, None if server_side else "localhost")
        while True:
            try:
                self.obj.do_handshake()
                break
            except ssl.SSLWantReadError:
                raw.sendall(out.read())
                self.more()
        raw.sendall(out.read())

    def more(self):
        if self.pace:
            time.sleep(self.pace)
        b = self.raw.recv(1000 if self.pace else 16384)
        if b:
            self.into.write(b)
        else:
            self.into.write_eof()

    def send_some(self):
        """One record if there is room for it; a closed connection takes none."""
        try:
            if select.select([], [self.raw], [], 0)[1]:
                self.obj.write(bytes(1000))
                self.raw.sendall(self.out.read())
        except OSError:
            pass

    def recv(self):
        while True:
            try:
                return self.obj.read(16384)
            except ssl.SSLWantReadError:
                self.more()

    def wait_reset(self):
        """Until the reset or the end is here, with nothing read; False if the
        system suppressed the RST so only reading (opening the window) brings it."""
        kq = select.kqueue()
        change = [select.kevent(self.raw, select.KQ_FILTER_READ, select.KQ_EV_ADD | select.KQ_EV_CLEAR)]
        until = time.monotonic() + 20
        while True:
            for e in kq.control(change, 1, max(0, until - time.monotonic())):
                if e.flags & select.KQ_EV_EOF:
                    kq.close()
                    return True
            if time.monotonic() >= until:
                kq.close()
                return False
            change = None

class Run:
    """One process with its connections."""
    def __init__(self, way, mode):
        self.way, self.mode, self.late, self.resets, self.whole = way, mode, 0, 0, 0
        self.server = way == "server"
        self.n = 12 if mode == "never reads, process exits" else 5
        self.srv = [] if self.server else [small(socket.socket()) for _ in range(self.n)]
        for s in self.srv:
            s.bind(("127.0.0.1", 0))
            s.listen(1)
            s.settimeout(30)
        where = cert + ":" + key if self.server else ",".join(str(s.getsockname()[1]) for s in self.srv)
        self.said = [{} for _ in range(self.n)]
        self.cv = threading.Condition()
        self.child = subprocess.Popen([exe, "lateclose", way, where, *modes[mode], str(self.n)], env={"SSL_CERT_FILE": cert}, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        self.threads = [threading.Thread(target=self.guarded, args=(i,)) for i in range(self.n)]
        self.threads.append(threading.Thread(target=self.listen))
        for t in self.threads:
            t.start()

    def listen(self):
        for line in self.child.stdout:
            if not line[:1].isdigit(): # of a panic
                continue
            i, what, arg = line.rstrip("\n").split(" ", 2)
            with self.cv:
                self.said[int(i)][what] = arg
                self.closed_at = time.monotonic()
                self.cv.notify_all()
        self.exited_at = time.monotonic()

    def wait(self, ready, why):
        with self.cv:
            if not self.cv.wait_for(ready, 30):
                raise Exception("%s: %s" % (why, self.said))

    def finish(self):
        if self.mode in killed:
            self.wait(lambda: all("all" in x or "part" in x or "error" in x for x in self.said), "no close")
            t0 = time.monotonic()
            if "SIG" in self.mode:
                self.child.send_signal(killed[self.mode])
            rc = self.child.wait(timeout=30)
            took = time.monotonic() - t0
            lines.append("std/tls lateclose %s, peer %s: %.2f s to end" % (self.way, self.mode, took))
            if rc != -killed[self.mode] or took > 2:
                failed.append("%s, %s: exit code %d after %.1f s" % (self.way, self.mode, rc, took))
        for t in self.threads[:self.n]:
            t.join()
        try:
            self.child.stdin.write("\n")
            self.child.stdin.close()
        except OSError:
            pass
        try:
            if self.child.wait(timeout=30) != (-killed[self.mode] if self.mode in killed else 0):
                failed.append("%s, %s: exit code %d" % (self.way, self.mode, self.child.returncode))
        except subprocess.TimeoutExpired:
            failed.append("%s, %s: still running" % (self.way, self.mode))
            self.child.kill()
            self.child.wait()
        self.threads[self.n].join()
        if self.mode == "never reads, process exits":
            took = self.exited_at - self.closed_at
            lines.append("std/tls lateclose %s, peer %s: %.1f s to exit, %d of %d with data still to go" % (self.way, self.mode, took, self.late, self.n))
            # 5 to 10 s for all peers together, and time for a busy machine.
            if not 4 < took < 14:
                failed.append("%s, %s: %.1f s to exit" % (self.way, self.mode, took))
        if self.mode.startswith("never reads") and self.mode not in killed and not self.resets:
            failed.append("%s, %s: no reset for data that never went" % (self.way, self.mode))
        if self.mode == "reads slowly, one may wait" and not (self.resets and self.whole):
            failed.append("%s, %s: %d resets, %d complete" % (self.way, self.mode, self.resets, self.whole))
        if not self.late:
            failed.append("%s, %s: no close returned with data still to go" % (self.way, self.mode))

    def guarded(self, i):
        try:
            self.peer(i)
        except BaseException as e:
            failed.append("%s, %s, %d: %r" % (self.way, self.mode, i, e))

    def peer(self, i):
        said, total = self.said[i], (i % 8 + 3) * len(piece)
        if self.server:
            self.wait(lambda: "port" in said, "no port")
            raw = small(socket.socket())
            raw.settimeout(30)
            raw.connect(("127.0.0.1", int(said["port"])))
            ctx = ssl.create_default_context(cafile=cert)
        else:
            raw = self.srv[i].accept()[0]
            self.srv[i].close()
            raw.settimeout(30)
            ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            ctx.load_cert_chain(cert, key)
        s = Tls(ctx, raw, not self.server)
        if self.mode == "reads slowly and sends":
            s.send_some() # unread when this side closes
        closed = lambda x: "all" in x or "part" in x or "error" in x
        self.wait(lambda: closed(said), "no close")
        # Whether data was still to go when the close returned, for sure.
        late = int(said.get("all", 0)) >= 500
        never = self.mode.startswith("never reads")
        full = "one may wait" in self.mode
        t0 = time.monotonic()
        if self.mode in killed:
            self.late += late
            self.child.wait(timeout=30)
            raw.close()
            return
        saw_eof = True
        if late and never:
            saw_eof = s.wait_reset()
        read_t0 = time.monotonic()
        if late and self.mode == "takes 1000 bytes at a time":
            s.pace = 0.002
        got, end = bytearray(), "end"
        try:
            while True:
                b = s.recv()
                if not b:
                    break
                got += b
                if self.mode == "reads slowly and sends":
                    s.send_some()
                if late and not s.pace:
                    time.sleep(3.5 * len(b) / total if self.mode.startswith("takes 3.5 s") else 0.05)
        except OSError as e:
            end = "reset" if isinstance(e, ConnectionResetError) else repr(e)
        read_took = time.monotonic() - read_t0
        took = time.monotonic() - t0
        raw.close()
        whole = "all" in said
        ms = int(said.get("all", said.get("part", "-1")))
        if late:
            self.late += 1
        self.resets += late and end == "reset"
        if not saw_eof:
            # macOS 27 can suppress a burst of loopback RSTs (rst_rlc), leaving
            # SO_ERROR=0 until the peer reads and opens its window to the closed
            # server. Accept that only if reading gets a reset at once; a live
            # server would finish the stream instead.
            ok = end == "reset" and read_took < 5
        elif not whole or late and (never or full) and end != "end":
            ok = end == "reset"
        else:
            ok = len(got) == total and end == "end"
            self.whole += ok
        ok = ok and 0 <= ms < 2000 and (piece * (i % 8 + 3)).startswith(got)
        what = "%s, peer %s, %d bytes" % (self.way, self.mode, total)
        note = "" if saw_eof else " (rst after read in %.1f s)" % read_took
        lines.append("std/tls lateclose %s: %s; %s, got %d in %.1f s, %s%s" % (what, "ok" if ok else "FAIL", said, len(got), took, end, note))
        if not ok:
            failed.append(what)

lines, failed = [], []
t0 = time.monotonic()
runs = [Run(way, mode) for way in ("server", "native", "wrap") for mode in modes]
# Those to kill come first: their peers wait 30 s for the end, and the others can take that long.
for r in sorted(runs, key=lambda r: r.mode not in killed):
    try:
        r.finish()
    except Exception as e: # the process must not outlive this one, which waits for its output
        failed.append("%s, %s: %r" % (r.way, r.mode, e))
        r.child.kill()
print("\n".join(sorted(lines)))
if failed:
    sys.exit("FAIL: std/tls lateclose: " + "; ".join(failed))
print("std/tls lateclose: %d connections, %d closed with data still to go, %.2f s" % (len(lines), sum(r.late for r in runs), time.monotonic() - t0))
PYEOF
"$PYTHON" "$work/peer.py" "$TMP/tls_e2e" "$work/cert.pem" "$work/key.pem"
}

ios_link() {
# iOS (`[link.ios]`): the same client links for the iOS device and the iOS Simulator, each binary stamped with its
# platform. Built and linked only (no simulator is booted here); `PION_TLS_IOS_SIM_RUN=1` also runs the Simulator
# build in a booted simulator (`xcrun simctl spawn`, the device `PION_TLS_IOS_SIM_DEVICE`, default `booted`) against
# the same local server, as the rounds above.
  T=$1
  case "$T" in ios_sim_arm64) SDK=iphonesimulator WANT=IOSSIMULATOR ;; *) SDK=iphoneos WANT=IOS ;; esac
  if ! xcrun --sdk "$SDK" --show-sdk-path >/dev/null 2>&1; then
    if [ "${GITHUB_ACTIONS:-}" = "true" ]; then
      echo "FAIL: $SDK SDK missing on the macOS runner" >&2
      exit 1
    fi
    echo "NOTE: $SDK SDK not installed; skipping the $T std/tls link check"
    return 0
  fi
  # Reuse the outer PION_CACHE_DIR warmed by the host build (object keys include target).
  "$PIONC" build --target "$T" -o "$work/tls_e2e_$T" "$HERE"
  PLAT="$(xcrun vtool -show-build "$work/tls_e2e_$T" | awk '$1 == "platform" { print $2; exit }')"
  if [ "$PLAT" != "$WANT" ]; then
    echo "FAIL: std/tls e2e for $T is platform '$PLAT', expected $WANT" >&2
    exit 1
  fi
  echo "std/tls links for $T (platform $PLAT, $(wc -c < "$work/tls_e2e_$T" | tr -d ' ') B)"
  if [ "$T" = ios_sim_arm64 ] && [ "${PION_TLS_IOS_SIM_RUN:-0}" = 1 ]; then
    codesign --force --sign - "$work/tls_e2e_$T" >/dev/null
    VER="${TLS_VERSIONS%% *}"
    round "$VER" xcrun simctl spawn "${PION_TLS_IOS_SIM_DEVICE:-booted}" "$work/tls_e2e_$T"
    echo "std/tls e2e PASSED in the iOS Simulator (server max TLS $VER)"
  fi
}

android_link() {
  T=$1
  # Reuse the outer PION_CACHE_DIR warmed by the host build (object keys include target).
  "$PIONC" build --target "$T" -o "$work/tls_e2e_$T" "$HERE"
  if [ ! -s "$work/tls_e2e_$T" ]; then
    echo "FAIL: std/tls binary empty for $T" >&2
    exit 1
  fi
  echo "[SUMMARY] std/tls android_cross_link target=$T bytes=$(wc -c < "$work/tls_e2e_$T" | tr -d ' ')"
}

# Each group runs with errexit outside a conditional. Reap in launch order
# so diagnostics are contiguous and stable regardless of completion order.
start() {
  work="$TMP/$1"
  mkdir "$work"
  shift
  cancelled=0
  trap 'cancelled=1' HUP INT TERM
  (
    set -eu
    trap 'echo $? > "$work/status"' EXIT
    trap 'exit 1' HUP INT TERM
    export TMPDIR="$work"
    "$@"
  ) >"$work/log" 2>&1 &
  pending="${pending:+$pending }$!:${work##*/}"
  trap 'exit 1' HUP INT TERM
  if [ "$cancelled" = 1 ]; then exit 1; fi
}

n=0
for VER in $TLS_VERSIONS; do
  n=$((n + 1))
  start "tls$n" host_round "$VER"
done
cancel_ops() {
  "$PYTHON" "$HERE/cancel_peer.py" "$TMP/tls_e2e" "$TMP/cert.pem" "$TMP/key.pem"
}
start cancellation cancel_ops
start checks checks
start duplex duplex
start sendclose sendclose
start coexist coexist
if [ "$(uname -s)" = Darwin ]; then
  start lateclose lateclose
  for T in ios_sim_arm64 ios_arm64; do
    start "$T" ios_link "$T"
  done
fi

# Android (`[link.android]`): verify `android_arm64` / `android_x64` cross-compilation
# when an Android NDK supported by `pionc`'s host toolchain probe (`darwin-*` /
# `linux-x86_64`) is available. The host-JVM SSLEngine E2E of the Android backend
# (run_android_jvm_e2e.sh) is its own E2E line: per PR on Linux, daily on macOS.

NDK_DIR="${ANDROID_NDK_HOME:-${ANDROID_NDK_ROOT:-}}"
NDK_CLANG=""
if [ -n "$NDK_DIR" ]; then
  for _host_tag in linux-x86_64 darwin-arm64 darwin-x86_64; do
    _cand="$NDK_DIR/toolchains/llvm/prebuilt/$_host_tag/bin/aarch64-linux-android24-clang"
    if [ -x "$_cand" ]; then
      NDK_CLANG="$_cand"
      break
    fi
  done
fi
if [ -n "$NDK_CLANG" ]; then
  for T in android_arm64 android_x64; do
    start "$T" android_link "$T"
  done
else
  echo "[SUMMARY] std/tls android_cross_link=skipped reason=no-supported-host-ndk"
fi

failed=0
for entry in $pending; do
  work="$TMP/${entry#*:}"
  rc=0
  wait "${entry%%:*}" || rc=$?
  pending=${pending#"$entry"}
  pending=${pending# }
  cat "$work/log"
  status=$(cat "$work/status" 2>/dev/null || echo missing)
  if [ "$rc" != 0 ] || [ "$status" != 0 ]; then
    echo "FAIL: std/tls ${entry#*:} (wait=$rc, status=$status)" >&2
    failed=1
  fi
done
[ "$failed" = 0 ] || exit 1
echo "[SUMMARY] std/tls e2e PASSED (server max TLS: $TLS_VERSIONS)"
