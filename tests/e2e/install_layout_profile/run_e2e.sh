#!/bin/sh
# `--profile` works from an installed toolchain (the layout scripts/install.sh writes, the same
# as a release package: bin/, lib/, share/pion/runtime), in an empty environment, with the
# lib/libpionrt_prof.a every non-Windows release package carries. About 1.5 s; the on-demand
# build from share/pion/runtime (what Windows packages rely on) costs ~3 s more and is left
# out of the merge path.
# Linux x86_64 only (the one place on the merge path; the published packages are checked by a
# scheduled workflow).
# Usage: sh tests/e2e/install_layout_profile/run_e2e.sh <pionc>
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  *) PIONC="$(CDPATH= cd -- "$(dirname -- "$PIONC")" && pwd)/$(basename -- "$PIONC")" ;;
esac
ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)"

fail() {
  echo "FAIL (install_layout_profile): $*" >&2
  exit 1
}

if [ "$(uname -s):$(uname -m)" != "Linux:x86_64" ]; then
  echo "SKIP: install_layout_profile runs on Linux x86_64 only"
  exit 0
fi
[ -s "$ROOT_DIR/out/libpionrt_prof.a" ] || fail "missing $ROOT_DIR/out/libpionrt_prof.a (bootstrap first)"

TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
T0=$(date +%s)
PIONC="$PIONC" PION_CACHE_DIR="$TMP_DIR/cas-install" sh "$ROOT_DIR/scripts/install.sh" --prefix "$TMP_DIR/tc" --no-bootstrap > "$TMP_DIR/install.log" 2>&1 \
  || { cat "$TMP_DIR/install.log" >&2; fail "install.sh --no-bootstrap failed"; }
[ -s "$TMP_DIR/tc/lib/libpionrt_prof.a" ] || fail "install.sh did not install lib/libpionrt_prof.a"

# Absolute __FILE__ paths would give the same QBE sources a different host fingerprint per checkout.
python3 -S - "$TMP_DIR/tc/bin/qbe" "$ROOT_DIR" <<'PY'
import os, sys
with open(sys.argv[1], "rb") as f:
    qbe = f.read()
for root in {sys.argv[2], os.path.realpath(sys.argv[2])}:
    prefix = os.path.join(root, "vendor/qbe/")
    if os.fsencode(prefix) in qbe:
        sys.exit(f"FAIL (install_layout_profile): installed qbe embeds {prefix}")
PY

run_profiled() {  # <label>: init + run --profile=rc of a hello, empty environment, own CAS
  d="$TMP_DIR/$1"
  mkdir -p "$d"
  (cd "$d" && env -i PATH=/usr/bin:/bin HOME="$d" PION_CACHE_DIR="$d/cas" "$TMP_DIR/tc/bin/pionc" init hello > /dev/null) \
    || fail "$1: pionc init failed"
  (cd "$d/hello" && env -i PATH=/usr/bin:/bin HOME="$d" PION_CACHE_DIR="$d/cas" "$TMP_DIR/tc/bin/pionc" run --profile=rc \
      --profile-out "$d/prof.json" . > "$d/run.log" 2>&1) || { cat "$d/run.log" >&2; fail "$1: pionc run --profile=rc failed"; }
  python3 -S -c 'import json, sys; d = json.load(open(sys.argv[1])); sys.exit(0 if d else 1)' "$d/prof.json" \
    || fail "$1: no profile JSON"
}

run_profiled prebuilt
sh "$ROOT_DIR/tests/e2e/install_layout_profile/missing.sh" "$PIONC"
sh "$ROOT_DIR/tests/e2e/install_layout_profile/selection.sh"
echo "install_layout_profile: OK ($(( $(date +%s) - T0 ))s)"
