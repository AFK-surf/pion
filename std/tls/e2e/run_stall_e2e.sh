#!/bin/sh
# macOS: a peer that stops reading for 10.6 s while the client still writes, then
# takes everything (stall_peer.py). Almost all of this is waiting, so it has a
# line of its own in the E2E list, which runs beside the shard's workers (PION_E2E_IDLE, scripts/run-e2e-parallel.sh).
#
#   [PYTHON=python3] sh std/tls/e2e/run_stall_e2e.sh <pionc>
set -eu
PIONC="$1"
PYTHON="${PYTHON:-python3}"
if [ "$(uname -s)" != Darwin ]; then
  echo "std/tls stalled peer: SKIPPED (macOS only)"
  exit 0
fi
HERE="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
trap 'exit 1' HUP INT TERM

openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 1 \
  -subj /CN=localhost -addext subjectAltName=DNS:localhost -addext extendedKeyUsage=serverAuth \
  -keyout "$TMP/key.pem" -out "$TMP/cert.pem" 2>/dev/null
"$PIONC" build -o "$TMP/tls_e2e" "$HERE"
"$PYTHON" "$HERE/stall_peer.py" "$TMP/tls_e2e" "$TMP/cert.pem" "$TMP/key.pem"
echo "std/tls stalled peer e2e PASSED"
