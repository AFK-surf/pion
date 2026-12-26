#!/bin/sh
# std/ioerr drift check: every errno / EAI_* / Windows error code name that
# csrc/pion_ioerr.h maps must be listed in SPEC.md's `std/ioerr` entry, so the
# documented table cannot fall behind the header.
#   sh scripts/check-ioerr-spec.sh
set -eu
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
HDR="$ROOT_DIR/std/ioerr/csrc/pion_ioerr.h"
SPEC="$ROOT_DIR/SPEC.md"
# The `std/ioerr` entry: from its bullet to the next top-level bullet.
ENTRY=$(awk '/^- \*\*`std\/ioerr`\*\*/ { on = 1; print; next } on && /^- \*\*/ { exit } on { print }' "$SPEC")
[ -n "$ENTRY" ] || { echo "FAIL: std/ioerr spec check: no std/ioerr entry in SPEC.md" >&2; exit 1; }
# Mapped names: `#ifdef E...` guards (errno, EAI_*) and the Windows names in
# the `case N: /* NAME ... */` comments.
NAMES=$( {
  sed -n 's/^#ifdef \(E[A-Z0-9_]*\)$/\1/p' "$HDR"
  sed -n 's/^ *case [0-9][0-9]*: *\/\* \([A-Z][A-Z0-9_]*\).*/\1/p' "$HDR"
} | sort -u)
N=0
MISSING=""
for NAME in $NAMES; do
  N=$((N + 1))
  case "$ENTRY" in
    *"\`$NAME\`"*) ;;
    *) MISSING="$MISSING $NAME" ;;
  esac
done
[ "$N" -ge 100 ] || { echo "FAIL: std/ioerr spec check: only $N mapped names found in $HDR (parser out of date?)" >&2; exit 1; }
if [ -n "$MISSING" ]; then
  echo "FAIL: std/ioerr spec check: mapped in pion_ioerr.h but missing from SPEC.md std/ioerr:$MISSING" >&2
  exit 1
fi
echo "[PASS] std/ioerr spec check: $N mapped error names all documented in SPEC.md"
