#!/bin/sh
# Seeded single-edit differential oracle (oracle.py has the details):
#   check  one warm `pionc check --server` session vs a fresh `pionc check --json`
#          with an empty CAS, round after round (ok + diagnostics byte-identical);
#   build  a warm CAS vs an empty CAS, round after round (native image, wasm32
#          module, run output and exit code, every cold CAS entry byte-identical).
# Eight edit classes: body, sig, decl, effect, generic, verify, data, trivia.
# PION_ORACLE_SEED (default 20261218) replays another sequence; a failure prints
# the seed, the round and the edits that led to it.
# Usage: sh tests/e2e/cas_incremental_oracle/run_e2e.sh <pionc>
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  *) PIONC="$(pwd)/$PIONC" ;;
esac
HERE="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/cas_oracle.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

T0=$(python3 -c 'import time; print(time.time())')
python3 -I "$HERE/oracle.py" "$PIONC" "$TMP_DIR"

# The oracle must reject a known-bad warm side: a server answering from a stale
# dependency snapshot, and a warm CAS whose objects were altered under their keys.
for inj in stale-reload:check corrupt-cas:build; do
  mode="${inj%%:*}"
  want="${inj#*:}"
  rm -rf "$TMP_DIR/self"
  mkdir -p "$TMP_DIR/self"
  set +e
  if [ "$want" = check ]; then
    OUT=$(PION_ORACLE_INJECT="$mode" PION_ORACLE_BUILD_ROUNDS=0 python3 -I "$HERE/oracle.py" "$PIONC" "$TMP_DIR/self" 2>&1)
  else
    OUT=$(PION_ORACLE_INJECT="$mode" PION_ORACLE_CHECK_ROUNDS=0 PION_ORACLE_BUILD_ROUNDS=2 python3 -I "$HERE/oracle.py" "$PIONC" "$TMP_DIR/self" 2>&1)
  fi
  RC=$?
  set -e
  if [ "$RC" -ne 1 ] || ! printf '%s' "$OUT" | grep -q "^FAIL (cas_incremental_oracle, seed [0-9]*): $want round "; then
    printf '%s\n' "$OUT" >&2
    echo "FAIL: cas_incremental_oracle self-test $mode was not caught (rc=$RC)" >&2
    exit 1
  fi
  echo "self-test $mode: caught at $(printf '%s\n' "$OUT" | sed -n 's/^FAIL (cas_incremental_oracle, seed [0-9]*): //p' | head -1)"
done
python3 -c 'import sys, time; print("PASS: cas_incremental_oracle (seed %s, %.2fs)" % (sys.argv[2], time.time() - float(sys.argv[1])))' "$T0" "${PION_ORACLE_SEED:-20261218}"
