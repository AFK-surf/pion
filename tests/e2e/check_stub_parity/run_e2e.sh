#!/bin/sh
# Diagnostics do not depend on whether dependencies are loaded from stubs or sources.
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/check_stub_parity.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "[e2e] check_stub_parity: the same bytes from stubs and sources, current lines after a dependency moved"
python3 -S "$DIR/stale.py" "$PIONC" "$TMP_DIR/stale"
python3 -S "$DIR/probe.py" "$PIONC" "$DIR/../../.." "$TMP_DIR/probe" --only check_stub_parity --random 40 --cap 200 --quiet
