#!/bin/sh
# A package above the group threshold is made unit by unit: after each edit of
# a seeded series a warm cache gives the program, the objects and the record
# of an empty one, at every --jobs, and makes only the units the edit reaches.
# PION_UNITS_SEED (default 20261225) replays another series.
# Usage: sh tests/e2e/pkg_units_incremental/run_e2e.sh <pionc>
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  *) PIONC="$(pwd)/$PIONC" ;;
esac
HERE="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/pkg_units.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

PION_NO_PROVENANCE=1 PION_CAS_TRACE=1 python3 -SI "$HERE/units.py" "$PIONC" "$TMP_DIR"
