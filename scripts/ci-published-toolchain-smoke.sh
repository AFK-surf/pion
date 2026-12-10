#!/bin/sh
# Smoke test of a published per-commit toolchain package (`setup-pion`
# `mode: fetch`): what the package must hold beyond the fetch's own self-test.
# Today: `pionc run --profile=rc` of a fresh `pionc init` package exits 0 and
# writes a non-empty profile, i.e. the package carries the profiling runtime
# (`libpionrt_prof.a`; downstream bootstraps without it hit E_PROFILE_RT_MISSING).
# Not run on Windows: its package has no profiling runtime yet (built on demand
# there, which needs a C compiler).
#
#   sh scripts/ci-published-toolchain-smoke.sh <pionc of the fetched package>
#   sh scripts/ci-published-toolchain-smoke.sh --miss "<setup-pion miss-reason>"
#       after a fetch miss: exit 0 (with a warning) when the package is not
#       published yet or could not be reached, 1 when it is published but broken
#       (checksum mismatch, wrong package, unsafe archive, failed self-test) or the
#       reason is unknown: a daily run that stays green on a broken package would
#       hide it from the patrol that watches red runs.
set -eu
if [ "${1:-}" = "--miss" ]; then
  WHY="${2:-}"
  case "$WHY" in
    "not published: "* | "HTTP "* | "network error "* | "fetch timeout"* | *": connection closed after "* | \
      "redirect from "* | "fetch exceeded its time budget"*)
      echo "::warning title=published toolchain not checked::$WHY"
      echo "published toolchain not checked (not published yet or unreachable): $WHY"
      exit 0 ;;
  esac
  echo "::error title=published toolchain broken::$WHY"
  echo "FAIL: published toolchain: the fetch rejected the published package: $WHY" >&2
  exit 1
fi
PIONC="${1:?usage: ci-published-toolchain-smoke.sh <pionc> | --miss <reason>}"
D=$(mktemp -d)
trap 'rm -rf "$D"' EXIT
export PION_CACHE_DIR="$D/cas"
(cd "$D" && "$PIONC" init hello > /dev/null)
rc=0
(cd "$D/hello" && "$PIONC" run --profile=rc --profile-out "$D/rc.json" .) > "$D/run.out" 2>&1 || rc=$?
cat "$D/run.out"
if [ "$rc" -ne 0 ]; then
  echo "FAIL: published toolchain: pionc run --profile=rc of a hello exited $rc" >&2
  exit 1
fi
if [ ! -s "$D/rc.json" ]; then
  echo "FAIL: published toolchain: pionc run --profile=rc wrote no profile" >&2
  exit 1
fi
echo "[PASS] published toolchain: pionc run --profile=rc of a hello ($(wc -c < "$D/rc.json" | tr -d ' ') B profile)"
