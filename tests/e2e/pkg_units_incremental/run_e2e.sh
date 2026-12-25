#!/bin/sh
# A package above the group threshold is made unit by unit: after each edit of
# a seeded series a warm cache gives the program, the objects and the record
# of an empty one, at every --jobs, and makes only the units the edit reaches.
# A body edit checks few of the files again (units.py), and says what a check of
# all of them says about the files that did not change (errors.py). After random
# edits of large packages it takes nothing from an earlier build that an empty
# cache would make otherwise (shadow.py, which also takes a number of edits).
# Units of later waves are made beside kept ones of the first (waves.py).
# PION_UNITS_SEED (default 20261225, shadow.py 17) replays another series.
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

export PION_NO_PROVENANCE=1 PION_CAS_TRACE=1
mkdir "$TMP_DIR/units" "$TMP_DIR/errors" "$TMP_DIR/shadow" "$TMP_DIR/waves"
python3 -SI "$HERE/errors.py" "$PIONC" "$TMP_DIR/errors" > "$TMP_DIR/errors.log" 2>&1 &
errors=$!
python3 -SI "$HERE/shadow.py" "$PIONC" "$TMP_DIR/shadow" 16 > "$TMP_DIR/shadow.log" 2>&1 &
shadow=$!
python3 -SI "$HERE/waves.py" "$PIONC" "$TMP_DIR/waves" > "$TMP_DIR/waves.log" 2>&1 &
waves=$!
python3 -SI "$HERE/units.py" "$PIONC" "$TMP_DIR/units"
wait "$errors" || { cat "$TMP_DIR/errors.log" >&2; exit 1; }
wait "$shadow" || { cat "$TMP_DIR/shadow.log" >&2; exit 1; }
wait "$waves" || { cat "$TMP_DIR/waves.log" >&2; exit 1; }
cat "$TMP_DIR/errors.log" "$TMP_DIR/shadow.log" "$TMP_DIR/waves.log"
