#!/bin/sh
# sh test-windows-std.sh <pionc> <root> <list file> <std/pkg>...
# One worker pool across all roots, with the CLI order checked in the report.
# <list file> is what `std-pkgs.sh unit-windows` printed, one package a line. The
# packages to run come as arguments, so a package lost on the way here, or by
# pionc, no longer matches the file and fails the step.
set -eu
PIONC=$1
ROOT_DIR=$2
STD_LIST=$3
shift 3
STD_UNIT="$*"
STD_WANT=$(tr -s '\r\n' '  ' < "$STD_LIST")
STD_WANT=${STD_WANT% }
if [ -z "$STD_WANT" ] || [ "$STD_UNIT" != "$STD_WANT" ]; then
  echo "FAIL: std unit tests were given '$STD_UNIT', std-pkgs.sh lists '$STD_WANT'" >&2
  exit 1
fi

run_std_units() {
  _unit_roots=
  set --
  for TPKG in examples/text_stats $STD_UNIT; do
    set -- "$@" "$ROOT_DIR/$TPKG"
    _unit_roots="$_unit_roots $TPKG"
  done
  _unit_rc=0
  # Omit --events here so pionc overlaps building and running across the roots.
  printf 'Starting unit tests:%s\n' "$_unit_roots" >&2
  PKG_JSON=$("$PIONC" test --json "$@") || _unit_rc=$?
  printf 'pionc_win test --json%s -> %s\n' "$_unit_roots" "$PKG_JSON"
  [ "$_unit_rc" -eq 0 ] || return "$_unit_rc"
  printf '%s' "$PKG_JSON" | python3 -S -c '
import json, sys
from itertools import groupby

report = json.load(sys.stdin.buffer)
expected = [root.rsplit("/", 1)[-1] for root in ["examples/text_stats", *sys.argv[1].split()]]
tests = report["tests"]
if (report["ok"] is not True or type(tests) is not list
        or any(type(report[k]) is not int for k in ("failed", "passed", "total"))
        or report["failed"] != 0 or report["passed"] != len(tests) or report["total"] != len(tests)
        or any(t["ok"] is not True or not isinstance(t["name"], str) for t in tests)):
    sys.exit("FAIL: inconsistent or failed unit tests")
groups = [pkg for pkg, _ in groupby(t["pkg"] for t in tests)]
if report["packages"] != expected or groups != expected:
    sys.exit("FAIL: unexpected unit test packages or order")
print("[SUMMARY] std_tests: %d packages, %d tests (%s)" % (len(expected), len(tests), ", ".join(
    "%s %d" % (pkg, sum(t["pkg"] == pkg for t in tests)) for pkg in expected)))
' "$STD_WANT"
}
run_std_units
