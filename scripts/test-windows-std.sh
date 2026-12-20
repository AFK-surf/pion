#!/bin/sh
# One worker pool across all roots, with the CLI order checked in the report.
set -eu
PIONC=$1
ROOT_DIR=$2
STD_UNIT=$3

run_std_units() {
  _unit_roots=
  for TPKG in examples/text_stats $STD_UNIT; do
    set -- "$@" "$ROOT_DIR/$TPKG"
    _unit_roots="$_unit_roots $TPKG"
  done
  _unit_rc=0
  # Omit --events here so pionc overlaps building and running across the 12 roots.
  printf 'Starting unit tests:%s\n' "$_unit_roots" >&2
  PKG_JSON=$("$PIONC" test --json "$@") || _unit_rc=$?
  printf 'pionc_win test --json%s -> %s\n' "$_unit_roots" "$PKG_JSON"
  [ "$_unit_rc" -eq 0 ] || return "$_unit_rc"
  printf '%s' "$PKG_JSON" | python3 -c '
import json, sys
from itertools import groupby

report = json.load(sys.stdin.buffer)
expected = [root.rsplit("/", 1)[-1] for root in sys.argv[1].split()]
tests = report["tests"]
if (report["ok"] is not True or type(tests) is not list
        or any(type(report[k]) is not int for k in ("failed", "passed", "total"))
        or report["failed"] != 0 or report["passed"] != len(tests) or report["total"] != len(tests)
        or any(t["ok"] is not True or not isinstance(t["name"], str) for t in tests)):
    sys.exit("FAIL: inconsistent or failed unit tests")
groups = [pkg for pkg, _ in groupby(t["pkg"] for t in tests)]
if report["packages"] != expected or groups != expected:
    sys.exit("FAIL: unexpected unit test packages or order")
' "$_unit_roots"
}
run_std_units
