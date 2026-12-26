#!/bin/sh
# Several threads in `tls_accept` on one listener, with clients that say nothing
# or a byte now and then (accept_peer.py). Almost all of this is waiting for the
# 10 s that a handshake may take, so its line in the E2E list runs beside the
# shard's workers (PION_E2E_IDLE, scripts/run-e2e-parallel.sh).
#
#   [PYTHON=python3] sh std/tls/e2e/run_accept_e2e.sh <pionc>
set -eu
PIONC="$1"
PYTHON="${PYTHON:-python3}"
HERE="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
trap 'exit 1' HUP INT TERM

openssl req -x509 -newkey rsa:2048 -nodes -days 1 \
  -subj /CN=localhost -addext subjectAltName=DNS:localhost -addext extendedKeyUsage=serverAuth \
  -keyout "$TMP/key.pem" -out "$TMP/cert.pem" 2>/dev/null
"$PIONC" build -o "$TMP/tls_serve" "$HERE/serve"
"$PYTHON" "$HERE/accept_peer.py" "$TMP/tls_serve" "$TMP/cert.pem" "$TMP/key.pem"
echo "std/tls accept e2e PASSED"
