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

T0=$(python3 -S -c 'import time; print(time.time())')
python3 -SI "$HERE/oracle.py" "$PIONC" "$TMP_DIR"

# The oracle must reject known-bad warm sides: stale dependency reload, dropped
# app overlay, corrupted warm-CAS object bytes, and stale warm wasm32 outputs.
for inj in stale-reload:check drop-overlay:check corrupt-cas:build stale-wasm:build; do
  mode="${inj%%:*}"
  want="${inj#*:}"
  rm -rf "$TMP_DIR/self"
  mkdir -p "$TMP_DIR/self"
  set +e
  if [ "$want" = check ]; then
    OUT=$(PION_ORACLE_INJECT="$mode" PION_ORACLE_BUILD_ROUNDS=0 PION_ORACLE_SHRINK=0 python3 -SI "$HERE/oracle.py" "$PIONC" "$TMP_DIR/self" 2>&1)
  else
    OUT=$(PION_ORACLE_INJECT="$mode" PION_ORACLE_CHECK_ROUNDS=0 PION_ORACLE_BUILD_ROUNDS=2 PION_ORACLE_SHRINK=0 python3 -SI "$HERE/oracle.py" "$PIONC" "$TMP_DIR/self" 2>&1)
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

# Self-test (a): ddmin shrinking reduces a multi-step stale-reload sequence and
# persists a valid witness JSON file.
WITNESS_OUT="$TMP_DIR/shrunk-witness.json"
rm -rf "$TMP_DIR/self"
mkdir -p "$TMP_DIR/self"
set +e
SHRINK_OUT=$(PION_ORACLE_INJECT=stale-reload PION_ORACLE_SEED=20261230 PION_ORACLE_BUILD_ROUNDS=0 \
  PION_ORACLE_SAVE_WITNESS="$WITNESS_OUT" python3 -SI "$HERE/oracle.py" "$PIONC" "$TMP_DIR/self" 2>&1)
SHRINK_RC=$?
set -e
if [ "$SHRINK_RC" -ne 1 ] || [ ! -s "$WITNESS_OUT" ]; then
  printf '%s\n' "$SHRINK_OUT" >&2
  echo "FAIL: cas_incremental_oracle shrink self-test did not fail/save witness (rc=$SHRINK_RC)" >&2
  exit 1
fi
SHRINK_INFO=$(python3 -SI - "$WITNESS_OUT" "$SHRINK_OUT" <<'PY'
import json, re, sys
path, text = sys.argv[1], sys.argv[2]
doc = json.load(open(path, encoding="utf-8"))
assert doc.get("version") == 1, doc
ws = doc.get("witnesses")
assert isinstance(ws, list) and len(ws) == 1, doc
w = ws[0]
assert w["layer"] == "check", w
assert isinstance(w["edits"], list) and 1 <= len(w["edits"]) <= 2, w
assert isinstance(w["cause"], str) and w["cause"].startswith("check:"), w
m = re.search(r"shrunk: (\d+) -> (\d+) edits", text)
assert m and int(m.group(1)) >= 3 and int(m.group(2)) == len(w["edits"]), text
print("%s -> %s edits (cause=%s)" % (m.group(1), m.group(2), w["cause"]))
PY
)
echo "self-test shrink: $SHRINK_INFO"

# Self-test (b): witness priority replay catches stale-reload even with 0 random
# rounds, and passes cleanly when no fault is injected.
rm -rf "$TMP_DIR/self"
mkdir -p "$TMP_DIR/self"
set +e
REPLAY_FAIL=$(PION_ORACLE_INJECT=stale-reload PION_ORACLE_WITNESS_FILE="$WITNESS_OUT" \
  PION_ORACLE_CHECK_ROUNDS=0 PION_ORACLE_BUILD_ROUNDS=0 python3 -SI "$HERE/oracle.py" "$PIONC" "$TMP_DIR/self" 2>&1)
REPLAY_FAIL_RC=$?
set -e
if [ "$REPLAY_FAIL_RC" -ne 1 ] || ! printf '%s' "$REPLAY_FAIL" | grep -q "^FAIL (cas_incremental_oracle, witness "; then
  printf '%s\n' "$REPLAY_FAIL" >&2
  echo "FAIL: cas_incremental_oracle witness replay did not catch stale-reload (rc=$REPLAY_FAIL_RC)" >&2
  exit 1
fi
rm -rf "$TMP_DIR/self"
mkdir -p "$TMP_DIR/self"
REPLAY_OK=$(PION_ORACLE_WITNESS_FILE="$WITNESS_OUT" \
  PION_ORACLE_CHECK_ROUNDS=0 PION_ORACLE_BUILD_ROUNDS=0 python3 -SI "$HERE/oracle.py" "$PIONC" "$TMP_DIR/self" 2>&1)
if ! printf '%s' "$REPLAY_OK" | grep -q "^witness replay: 1 check, 0 build passed"; then
  printf '%s\n' "$REPLAY_OK" >&2
  echo "FAIL: cas_incremental_oracle witness replay did not pass cleanly without injection" >&2
  exit 1
fi
echo "self-test witness-replay: caught under stale-reload, passed clean with 0 random rounds"
python3 -S -c 'import sys, time; print("PASS: cas_incremental_oracle (seed %s, %.2fs)" % (sys.argv[2], time.time() - float(sys.argv[1])))' "$T0" "${PION_ORACLE_SEED:-20261218}"
