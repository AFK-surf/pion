#!/bin/sh
set -eu
# extract.sh <pionc> <out>: what `pionc extract-lean` writes for the packages of
# tests/lean/extract-pkgs.txt, those of `check` in <out>/check, those of `run` in <out>/run.
PIONC=$1
OUT=$2
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
rm -rf "$OUT"
mkdir -p "$OUT"
while read -r what pkg; do
  case "$what" in
    ''|'#'*) ;;
    check|run) "$PIONC" extract-lean --out "$OUT/$what" "$ROOT/$pkg" ;;
    *) echo "FAIL: tests/lean/extract-pkgs.txt: $what $pkg" >&2; exit 1 ;;
  esac
done < "$ROOT/tests/lean/extract-pkgs.txt"
