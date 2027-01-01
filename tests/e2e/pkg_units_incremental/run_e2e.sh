#!/bin/sh
# A package above the group threshold is made unit by unit: after each edit of
# a seeded series a warm cache gives the program, the objects and the record
# of an empty one, at every --jobs, and makes only the units the edit reaches.
# A body edit checks few of the files again (units.py), and says what a check of
# all of them says about the files that did not change (errors.py). After random
# edits of large packages it takes nothing from an earlier build that an empty
# cache would make otherwise (shadow.py, which also takes a number of edits).
# Units of later waves are made beside kept ones of the first (waves.py).
# PION_UNITS_SEED (default 20261225, baseline shadow 17) replays another series.
# PION_SHADOW_SEED overrides the extra dynamic shadow seed (default: derived from HEAD or shadow.py).
# Usage: sh tests/e2e/pkg_units_incremental/run_e2e.sh <pionc>
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  *) PIONC="$(pwd)/$PIONC" ;;
esac
HERE="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
BASE_SHADOW_SEED="${PION_UNITS_SEED:-17}"
if [ -n "${PION_SHADOW_SEED:-}" ]; then
  SHADOW_SEED="$PION_SHADOW_SEED"
elif head_sha="$(git -C "$HERE/../../.." rev-parse HEAD 2>/dev/null)" && [ -n "$head_sha" ]; then
  SHADOW_SEED="$(python3 -SI -c 'import sys; n = int(sys.argv[1][:8], 16) % 2147483647 or 1; print(18 if n == int(sys.argv[2]) else n)' "$head_sha" "$BASE_SHADOW_SEED")"
else
  SHADOW_SEED="$(python3 -SI -c 'import hashlib, sys; n = int(hashlib.sha256(open(sys.argv[1], "rb").read()).hexdigest()[:8], 16) % 2147483647 or 1; print(18 if n == int(sys.argv[2]) else n)' "$HERE/shadow.py" "$BASE_SHADOW_SEED")"
fi
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/pkg_units.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

# Reuse pre-warmed ccver/ probes from the harness (or warm once standalone).
_pu_ccver_nonempty() {
  [ -n "${1:-}" ] && [ -d "$1" ] || return 1
  for _pu_cf in "$1"/*; do
    [ -f "$_pu_cf" ] && return 0
  done
  return 1
}
if [ -z "${TOOLCHAINS:-}" ] && ! _pu_ccver_nonempty "${PION_E2E_CCVER_SEED:-}"; then
  _pu_cs="$TMP_DIR/ccver_seed"
  mkdir -p "$_pu_cs/pkg/src" "$_pu_cs/cas"
  printf '[package]\nname = "ccseed"\nversion = "0.1.0"\n[link]\nc_sources = ["s.c"]\n' > "$_pu_cs/pkg/pion.toml"
  printf 'int ccseed_val(void) { return 1; }\n' > "$_pu_cs/pkg/s.c"
  printf 'extern "C" fn ccseed_val() -> Int = "ccseed_val"\npub fn main() -> Int { unsafe { ccseed_val() } }\n' > "$_pu_cs/pkg/src/main.pion"
  if PION_CACHE_DIR="$_pu_cs/cas" "$PIONC" build -o "$_pu_cs/bin" "$_pu_cs/pkg" >/dev/null 2>&1 && _pu_ccver_nonempty "$_pu_cs/cas/ccver"; then
    export PION_E2E_CCVER_SEED="$_pu_cs/cas/ccver"
  fi
  rm -rf "$_pu_cs/pkg" "$_pu_cs/bin"
fi

export PION_NO_PROVENANCE=1 PION_CAS_TRACE=1
mkdir "$TMP_DIR/units" "$TMP_DIR/errors" "$TMP_DIR/shadow" "$TMP_DIR/shadow_dyn" "$TMP_DIR/waves" "$TMP_DIR/decls" "$TMP_DIR/xpkg_asks"
python3 -SI "$HERE/errors.py" "$PIONC" "$TMP_DIR/errors" > "$TMP_DIR/errors.log" 2>&1 &
errors=$!
python3 -SI "$HERE/shadow.py" "$PIONC" "$TMP_DIR/shadow" 16 "$BASE_SHADOW_SEED" > "$TMP_DIR/shadow.log" 2>&1 &
shadow=$!
python3 -SI "$HERE/shadow.py" "$PIONC" "$TMP_DIR/shadow_dyn" 8 "$SHADOW_SEED" > "$TMP_DIR/shadow_dyn.log" 2>&1 &
shadow_dyn=$!
python3 -SI "$HERE/waves.py" "$PIONC" "$TMP_DIR/waves" > "$TMP_DIR/waves.log" 2>&1 &
waves=$!
python3 -SI "$HERE/decls.py" "$PIONC" "$TMP_DIR/decls" > "$TMP_DIR/decls.log" 2>&1 &
decls=$!
python3 -SI "$HERE/xpkg_asks.py" "$PIONC" "$TMP_DIR/xpkg_asks" > "$TMP_DIR/xpkg_asks.log" 2>&1 &
xpkg_asks=$!
python3 -SI "$HERE/units.py" "$PIONC" "$TMP_DIR/units"
wait "$errors" || { cat "$TMP_DIR/errors.log" >&2; exit 1; }
wait "$shadow" || { cat "$TMP_DIR/shadow.log" >&2; echo "FAIL (pkg_units_incremental): reproduce with PION_SHADOW_SEED=$BASE_SHADOW_SEED" >&2; exit 1; }
wait "$shadow_dyn" || { cat "$TMP_DIR/shadow_dyn.log" >&2; echo "FAIL (pkg_units_incremental): dynamic shadow failed; reproduce with PION_SHADOW_SEED=$SHADOW_SEED" >&2; exit 1; }
wait "$waves" || { cat "$TMP_DIR/waves.log" >&2; exit 1; }
wait "$decls" || { cat "$TMP_DIR/decls.log" >&2; exit 1; }
wait "$xpkg_asks" || { cat "$TMP_DIR/xpkg_asks.log" >&2; exit 1; }
cat "$TMP_DIR/errors.log" "$TMP_DIR/shadow.log" "$TMP_DIR/shadow_dyn.log" "$TMP_DIR/waves.log" "$TMP_DIR/decls.log" "$TMP_DIR/xpkg_asks.log"
