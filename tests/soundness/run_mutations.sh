#!/bin/sh
# Negative mutation gate of the trusted checkers: every chain (qbe_tv, qbe -K +
# check_abi.py, borrow_cert_core, region_cert, #verify + extract-lean [+ Lean]) accepts its
# control input and rejects >= 5 independent single-edit mutants of it, each for
# the stated reason (tests/soundness/mutations.py has the cases).
# No network. The Lean tier of the #verify chain runs only with
# PION_SOUNDNESS_LEAN_PROJ=<the Lake project of scripts/test-lean.sh, $LEAN_WORK/proj>.
# usage: sh tests/soundness/run_mutations.sh <pionc> [<qbe>]   (qbe: next to pionc)
set -eu

PIONC="${1:?usage: run_mutations.sh <pionc> [<qbe>]}"
case "$PIONC" in /*) ;; *) PIONC="$(pwd)/$PIONC" ;; esac
QBE="${2:-$(dirname -- "$PIONC")/qbe}"
case "$QBE" in /*) ;; *) QBE="$(pwd)/$QBE" ;; esac
[ -x "$QBE" ] || { echo "run_mutations.sh: no qbe at $QBE (pass it as the second argument)" >&2; exit 2; }
HERE="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/soundness_mut.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

PYTHONDONTWRITEBYTECODE=1 python3 "$HERE/mutations.py" "$PIONC" "$QBE" "$TMP_DIR"
echo "PASS: soundness mutation gate"
