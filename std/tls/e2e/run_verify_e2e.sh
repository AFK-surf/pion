#!/bin/sh
# Certificate verification really happens, on every platform's TLS backend:
# a verified handshake must fail, and for the expected reason (the probe checks
# the backend's own reason: OpenSSL X509_V_ERR, Apple SecTrust message,
# Schannel policy status), against
#   - a self-signed `localhost` certificate nobody trusts (no SSL_CERT_FILE),
#   - a certificate from the trusted test root for another host name,
#   - a `localhost` certificate from the trusted test root that expired in 2000
#     (the same key and request as the valid one: only the dates differ),
#   - `127.0.0.1` against the valid `localhost` certificate (IP not in it),
#   - `localhost` against a certificate with IP SANs only,
# and succeed against the valid `localhost` certificate and, by 127.0.0.1 and
# ::1, the IP-only one, and `cache.42` (a DNS name with a numeric last label)
# through tls_wrap_fd (Apple's SecTrust has been seen rejecting that name as
# a mismatch; there that one error is allowed too, and the summary says which
# happened). Refused before any TCP connection: numeric spellings
# other than canonical IPv4 (`127.1`, `0177.0.0.1`, ...), `:` strings that are
# not a bare IPv6 address (`fe80::1%lo`, `[::1]`, `localhost:443`, ...) and
# the empty name.
#
#   [PYTHON=python3] sh std/tls/e2e/run_verify_e2e.sh <pionc>
#
set -eu
PIONC="$1"
PYTHON="${PYTHON:-python3}"
HERE="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
T0=$(date +%s)
cd "$TMP"

# A throw-away root CA (its own subject, `Pion Verify Test Root`) issues the
# `good`, `other` and `expired` leaves; SSL_CERT_FILE trusts only that root.
# So each rejected case can fail for one reason only: `untrusted` is a
# self-signed leaf outside the trust store, `other` names another host,
# `expired` lapsed in 2000. Config files rather than `-subj`: MSYS2 would
# rewrite `/CN=...` as a path.
cat > root.cnf <<'CNFEOF'
[req]
distinguished_name = dn
x509_extensions = v3_ca
prompt = no

[dn]
CN = Pion Verify Test Root

[v3_ca]
basicConstraints = critical, CA:TRUE
keyUsage = critical, keyCertSign, cRLSign
subjectKeyIdentifier = hash
CNFEOF
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 2 \
  -config root.cnf -keyout root.key -out root.pem 2>/dev/null
mk_req_cnf() {
  cat > "$1" <<CNFEOF
[req]
distinguished_name = dn
x509_extensions = v3_ext
req_extensions = v3_ext
prompt = no

[dn]
CN = $2

[v3_ext]
subjectAltName = DNS:$2
extendedKeyUsage = serverAuth
CNFEOF
}
mk_req_cnf localhost.cnf localhost
mk_req_cnf other.cnf other.invalid
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 1 \
  -config localhost.cnf -keyout untrusted.key -out untrusted.pem 2>/dev/null
mkdir ca
: > ca/index.txt
echo 01 > ca/serial
cat > ca.cnf <<'CNFEOF'
[ca]
default_ca = d

[d]
dir = ca
database = ca/index.txt
new_certs_dir = ca
serial = ca/serial
default_md = sha256
policy = p
copy_extensions = copy
unique_subject = no
x509_extensions = leaf

[p]
commonName = supplied

[leaf]
basicConstraints = critical, CA:FALSE
keyUsage = critical, digitalSignature
authorityKeyIdentifier = keyid
CNFEOF
# issue <name> <req config> <ca date options...>
issue() {
  n="$1"
  cnf="$2"
  shift 2
  openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
    -config "$cnf" -keyout "$n.key" -out "$n.csr" 2>/dev/null
  openssl ca -batch -config ca.cnf -cert root.pem -keyfile root.key -in "$n.csr" "$@" -out "$n.pem" 2>/dev/null
}
issue good localhost.cnf -days 1
issue other other.cnf -days 1
# `expired` differs from `good` in its validity only: same root, same key and
# request (subject, SAN), so `good` succeeding is its control.
cp good.key expired.key
openssl ca -batch -config ca.cnf -cert root.pem -keyfile root.key -in good.csr \
  -startdate 20000101000000Z -enddate 20000102000000Z -out expired.pem 2>/dev/null
# `iponly`: IP SANs only (127.0.0.1, ::1), no DNS name.
cat > iponly.cnf <<'CNFEOF'
[req]
distinguished_name = dn
req_extensions = v3_ext
prompt = no

[dn]
CN = Pion Verify IP Only

[v3_ext]
subjectAltName = IP:127.0.0.1, IP:::1
extendedKeyUsage = serverAuth
CNFEOF
issue iponly iponly.cnf -days 1
# `private`: a DNS name whose last label is numeric (a private zone).
mk_req_cnf private.cnf cache.42
issue private private.cnf -days 1
cp root.pem trusted.pem
if command -v cygpath >/dev/null 2>&1; then
  TRUSTED="$(cygpath -w "$TMP/trusted.pem")"
else
  TRUSTED="$TMP/trusted.pem"
fi

cp "$HERE/loopback.py" loopback.py
cat > server.py <<'PYEOF'
# server.py <cert>:<connections>[:<bind address>] ... : one TLS listener per
# argument, each serving exactly that many connections, then closing. The
# ports go out on one line (0 when the address cannot be bound, e.g. no IPv6).
# The default address is loopback.py's: 127.0.0.1, and on Windows also ::1.
import os, socket, ssl, sys, threading
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from loopback import loopback_listener
specs = []
for a in sys.argv[1:]:
    name, count, *addr = a.split(":", 2)
    addr = addr[0] if addr else "127.0.0.1"
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(name + ".pem", name + ".key")
    try:
        s = loopback_listener(8, (), addr)
        s.settimeout(90)
    except OSError:
        s = None
    specs.append((s, ctx, int(count)))
print(" ".join(str(s.getsockname()[1]) if s else "0" for s, _, _ in specs), flush=True)
def serve(s, ctx, n):
    for _ in range(n):
        try:
            c, _ = s.accept()
        except OSError:
            return
        try:
            t = ctx.wrap_socket(c, server_side=True)
            t.close()
        except (ssl.SSLError, OSError):
            c.close()
    s.close()
ts = [threading.Thread(target=serve, args=sp) for sp in specs if sp[0]]
for t in ts:
    t.start()
for t in ts:
    t.join()
PYEOF

"$PIONC" build -o "$TMP/probe" "$HERE/probe"
# Ambiguous numeric spellings of 127.0.0.1: refused before any connection.
AMBIGUOUS="127.1 0177.0.0.1 127.000.000.001 127.0.0.01 2130706433 0x7f.0.0.1 127.0.0.1. 1.2.3.4.5 127.-0.0.1 -1.2.3.4"
# ASCII outside letters, digits, `.`, `-`, `_` (OpenSSL 1.1.1 / 3.0 read
# `127.+0.0.1` as an IPv4 address).
BAD_CHAR="127.+0.0.1 +127.0.0.1 a/b user@host"
# Host strings with `:` that are not a bare IPv6 address: refused as well.
BAD_IPV6="fe80::1%lo [::1] ::1%1 ::ffff:127.1 localhost:443"
# The ports arrive through the pipe; a server that dies early ends it. Each
# listener closes after its last client. The 90 s accept timeout only bounds
# a missing client, allowing for slow process starts on busy Windows runners.
"$PYTHON" -I server.py untrusted:1 other:1 expired:1 good:2 iponly:2 iponly:1:::1 private:1 | {
  PORTS=""
  read PORTS || true
  # Python on Windows ends the line with CRLF.
  PORTS="$(printf '%s' "$PORTS" | tr -d '\r')"
  set -- $PORTS
  if [ $# = 7 ]; then
    P_UNTRUSTED=$1 P_OTHER=$2 P_EXPIRED=$3 P_GOOD=$4 P_IP=$5 P_IP6=$6 P_PRIVATE=$7
    set +e
    FAILED=""
    row() {
      label="$1"
      shift
      "$@" || FAILED="$FAILED $label"
    }
    if [ "$P_IP6" = 0 ]; then
      echo "SKIP: tls verify ::1 (no IPv6 loopback)"
      echo "ip6-san" > "$TMP/skipped"
    else
      row ip6-san env SSL_CERT_FILE="$TRUSTED" "$TMP/probe" accept ::1 "$P_IP6"
    fi
    row untrusted env -u SSL_CERT_FILE -u SSL_CERT_DIR "$TMP/probe" reject localhost "$P_UNTRUSTED" untrusted
    row wrong-host env SSL_CERT_FILE="$TRUSTED" "$TMP/probe" reject localhost "$P_OTHER" hostname
    row expired env SSL_CERT_FILE="$TRUSTED" "$TMP/probe" reject localhost "$P_EXPIRED" expired
    row valid env SSL_CERT_FILE="$TRUSTED" "$TMP/probe" accept localhost "$P_GOOD"
    row ip-not-in-cert env SSL_CERT_FILE="$TRUSTED" "$TMP/probe" reject 127.0.0.1 "$P_GOOD" ip
    row private-dns env SSL_CERT_FILE="$TRUSTED" "$TMP/probe" accept-wrap cache.42 "$P_PRIVATE" apple-may-reject \
      > "$TMP/cache42.out"
    cat "$TMP/cache42.out"

    # Split each list into arguments without expanding [::1] as a glob.
    set -f
    row ambiguous env SSL_CERT_FILE="$TRUSTED" "$TMP/probe" refused-batch "$P_IP" "ambiguous numeric host name" $AMBIGUOUS
    row bad-ipv6 env SSL_CERT_FILE="$TRUSTED" "$TMP/probe" refused-batch "$P_IP" "unsupported IPv6 host" $BAD_IPV6
    row bad-char env SSL_CERT_FILE="$TRUSTED" "$TMP/probe" refused-batch "$P_IP" "host name contains" $BAD_CHAR
    row empty-host env SSL_CERT_FILE="$TRUSTED" "$TMP/probe" refused "" "$P_IP" "empty host name"
    row space-in-host env SSL_CERT_FILE="$TRUSTED" "$TMP/probe" refused "local host" "$P_IP" "host name contains a NUL, control character or space"

    # Keep both P_IP connections last. The listener serves exactly two, so
    # any refused host that reached it would cost one of these rows its slot.
    row ip-san env SSL_CERT_FILE="$TRUSTED" "$TMP/probe" accept 127.0.0.1 "$P_IP"
    row dns-vs-ip-san env SSL_CERT_FILE="$TRUSTED" "$TMP/probe" reject localhost "$P_IP" hostname
    set -e
    echo "${FAILED:-ok}" > "$TMP/rc"
  else
    echo "FAIL: std/tls verify e2e: server reported ports \`$PORTS\`" >&2
  fi
  cat > /dev/null
}
RC="$(cat "$TMP/rc" 2>/dev/null || echo missing)"
[ "$RC" = "ok" ] || {
  echo "FAIL: std/tls verify e2e, failed rows: $RC" >&2
  exit 1
}
SKIPPED="$(cat "$TMP/skipped" 2>/dev/null || echo none)"
# The summary names only what ran (CI shows nothing but this line).
if [ "$SKIPPED" = none ]; then
  ACCEPTED="valid DNS / IPv4 SAN / IPv6 SAN certificates accepted"
else
  ACCEPTED="valid DNS / IPv4 SAN certificates accepted (IPv6 SAN not run)"
fi
if grep -q '^accepted (wrap cache.42)' "$TMP/cache42.out" 2>/dev/null; then
  CACHE42="cache.42 accepted as a DNS name"
else
  CACHE42="cache.42 passed to the backend and rejected by Apple SecTrust as a name mismatch"
fi
echo "[SUMMARY] std/tls verify e2e (SKIPPED: $SKIPPED): untrusted, wrong host, expired, IP not in cert and DNS name vs IP-only cert rejected for their own reason; $ACCEPTED; $CACHE42; ambiguous numeric, non-whitelisted ASCII, non-bare IPv6 and empty host names refused before connecting ($(( $(date +%s) - T0 ))s)"
