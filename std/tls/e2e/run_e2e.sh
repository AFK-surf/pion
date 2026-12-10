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
  if "$PYTHON" -c 'import ssl, sys; sys.exit(0 if ssl.HAS_TLSv1_3 else 1)' 2>/dev/null; then
    TLS_VERSIONS="1.3 1.2"
  else
    TLS_VERSIONS="1.2"
  fi
fi
HERE="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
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
"$PIONC" build -o "$TMP/tls_e2e" "$HERE"

cp "$HERE/loopback.py" "$TMP/loopback.py"
cat > "$TMP/server.py" <<'PYEOF'
import json, os, socket, ssl, sys, threading, time
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from loopback import loopback_listener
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
        out = json.dumps({"version": s.version(), "sni": seen["sni"], "cipher": s.cipher()[0], "alpn": s.selected_alpn_protocol() or ""}).encode()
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

echo "server: $("$PYTHON" -c 'import ssl; print(ssl.OPENSSL_VERSION)')"
for VER in $TLS_VERSIONS; do
  echo "=== std/tls e2e: server max TLS $VER ==="
  rm -f "$TMP/server.rc" "$TMP/client.rc"
  { "$PYTHON" "$TMP/server.py" "$TMP/cert.pem" "$TMP/key.pem" "$VER" 16; echo $? > "$TMP/server.rc"; } | {
    if read PORT STALL_PORT && [ -n "$PORT" ]; then
      PORT="$(printf '%s' "$PORT" | tr -d '\r')"
      STALL_PORT="$(printf '%s' "${STALL_PORT:-0}" | tr -d '\r')"
      if command -v cygpath >/dev/null 2>&1; then
        CERT_ENV="$(cygpath -w "$TMP/cert.pem")"
      else
        CERT_ENV="$TMP/cert.pem"
      fi
      set +e
      SSL_CERT_FILE="$CERT_ENV" "$TMP/tls_e2e" "$PORT" "TLSv$VER" "$STALL_PORT"
      echo $? > "$TMP/client.rc"
      set -e
    else
      echo "FAIL: server did not report a port" >&2
    fi
    cat
  }
  SRV_RC="$(cat "$TMP/server.rc" 2>/dev/null || echo missing)"
  CLI_RC="$(cat "$TMP/client.rc" 2>/dev/null || echo missing)"
  if [ "$SRV_RC" != 0 ] || [ "$CLI_RC" != 0 ]; then
    echo "FAIL: std/tls e2e against TLS $VER server (client rc=$CLI_RC, server rc=$SRV_RC)" >&2
    exit 1
  fi
done
# Regression test: std/tls and std/http must not transitively pull in std/json.
# Verify directly via PION_CAS_TRACE on standalone consumers of std/tls and std/http
# (no `json` package compiled/loaded in the dependency graph), and confirm that
# depending on std/tls or std/http alongside an external `json` package checks
# cleanly without any split-identity diagnostic note.
COEX="$TMP/coexist"
mkdir -p "$COEX/ext_json" "$COEX/app_tls" "$COEX/app_http" "$COEX/app_tls_only" "$COEX/app_http_only" "$COEX/cas"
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
  TRACE="$(PION_CAS_TRACE=1 PION_CACHE_DIR="$COEX/cas" "$PIONC" build -o "$COEX/out_bin" "$PKG" 2>&1)"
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

# macOS: the frameworks are opened on first use, never linked (`csrc/tls_macos.c`):
# the only dynamic dependency is libSystem, and a framework table that cannot be
# completed makes every entry point fail with the same error, without leaks.
if [ "$(uname -s)" = Darwin ]; then
  "$PIONC" diag deps --allow /usr/lib/libSystem.B.dylib "$TMP/tls_e2e" > "$TMP/deps.txt" 2>&1 || {
    echo "FAIL: a std/tls program links more than libSystem on macOS:" >&2
    cat "$TMP/deps.txt" >&2
    exit 1
  }
  for SYM in nw_connection_create kSecAttrKeyType CFRelease _nw_parameters_configure_protocol_default_configuration; do
    "$TMP/tls_e2e" loadfail $SYM || {
      echo "FAIL: std/tls macOS load failure ($SYM)" >&2
      exit 1
    }
  done
  echo "std/tls macOS: only libSystem linked; framework load failure handled (4 symbols: a function, a data constant, a CoreFoundation function, a global block)"
fi

# iOS (`[link.ios]`): the same client links for the iOS device and the iOS Simulator, each binary stamped with its
# platform. Built and linked only (no simulator is booted here); `PION_TLS_IOS_SIM_RUN=1` also runs the Simulator
# build in a booted simulator (`xcrun simctl spawn`, the device `PION_TLS_IOS_SIM_DEVICE`, default `booted`) against
# the same local server, as the rounds above.
if [ "$(uname -s)" = Darwin ]; then
  for T in ios_sim_arm64 ios_arm64; do
    case "$T" in ios_sim_arm64) SDK=iphonesimulator WANT=IOSSIMULATOR ;; *) SDK=iphoneos WANT=IOS ;; esac
    if ! xcrun --sdk "$SDK" --show-sdk-path >/dev/null 2>&1; then
      if [ "${GITHUB_ACTIONS:-}" = "true" ]; then
        echo "FAIL: $SDK SDK missing on the macOS runner" >&2
        exit 1
      fi
      echo "NOTE: $SDK SDK not installed; skipping the $T std/tls link check"
      continue
    fi
    "$PIONC" build --target "$T" -o "$TMP/tls_e2e_$T" "$HERE"
    PLAT="$(xcrun vtool -show-build "$TMP/tls_e2e_$T" | awk '$1 == "platform" { print $2; exit }')"
    if [ "$PLAT" != "$WANT" ]; then
      echo "FAIL: std/tls e2e for $T is platform '$PLAT', expected $WANT" >&2
      exit 1
    fi
    echo "std/tls links for $T (platform $PLAT, $(wc -c < "$TMP/tls_e2e_$T" | tr -d ' ') B)"
  done
  if [ "${PION_TLS_IOS_SIM_RUN:-0}" = 1 ] && [ -f "$TMP/tls_e2e_ios_sim_arm64" ]; then
    codesign --force --sign - "$TMP/tls_e2e_ios_sim_arm64" >/dev/null
    VER="${TLS_VERSIONS%% *}"
    rm -f "$TMP/server.rc" "$TMP/client.rc"
    { "$PYTHON" "$TMP/server.py" "$TMP/cert.pem" "$TMP/key.pem" "$VER" 16; echo $? > "$TMP/server.rc"; } | {
      if read PORT STALL_PORT && [ -n "$PORT" ]; then
        PORT="$(printf '%s' "$PORT" | tr -d '\r')"
        STALL_PORT="$(printf '%s' "${STALL_PORT:-0}" | tr -d '\r')"
        set +e
        SIMCTL_CHILD_SSL_CERT_FILE="$TMP/cert.pem" xcrun simctl spawn "${PION_TLS_IOS_SIM_DEVICE:-booted}" "$TMP/tls_e2e_ios_sim_arm64" "$PORT" "TLSv$VER" "$STALL_PORT"
        echo $? > "$TMP/client.rc"
        set -e
      fi
      cat
    }
    if [ "$(cat "$TMP/server.rc" 2>/dev/null)" != 0 ] || [ "$(cat "$TMP/client.rc" 2>/dev/null)" != 0 ]; then
      echo "FAIL: std/tls e2e in the iOS Simulator" >&2
      exit 1
    fi
    echo "std/tls e2e PASSED in the iOS Simulator (server max TLS $VER)"
  fi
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
    "$PIONC" build --target "$T" -o "$TMP/tls_e2e_$T" "$HERE"
    if [ ! -s "$TMP/tls_e2e_$T" ]; then
      echo "FAIL: std/tls binary empty for $T" >&2
      exit 1
    fi
    echo "[SUMMARY] std/tls android_cross_link target=$T bytes=$(wc -c < "$TMP/tls_e2e_$T" | tr -d ' ')"
  done
else
  echo "[SUMMARY] std/tls android_cross_link=skipped reason=no-supported-host-ndk"
fi

echo "std/tls e2e PASSED (server max TLS: $TLS_VERSIONS)"
