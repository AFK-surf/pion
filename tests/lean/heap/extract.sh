#!/bin/sh
set -eu
# extract.sh <pionc> <out>: what `pionc extract-lean --heap` writes for the test packages.
#   <out>/run   heap_cases, code and diff_cases, which exec.py makes runnable;
#   <out>/real  the first two and heap_forms, to be checked against `PionLean.Sem`.
PIONC=$1
OUT=$2
LEAN=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
rm -rf "$OUT"
mkdir -p "$OUT"
for p in heap/heap_cases heap/code diff/diff_cases; do
  "$PIONC" extract-lean --heap --out "$OUT/run" "$LEAN/$p"
done
for p in heap_cases code heap_forms; do
  "$PIONC" extract-lean --heap --out "$OUT/real" "$LEAN/heap/$p"
done
