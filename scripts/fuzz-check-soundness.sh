#!/bin/sh
# Deterministic multi-seed frontend/concurrency soundness fuzzer (outside PR CI).
# Generates adversarial non-Send aliasing / lock-escape / closure / #into /
# nested-generic-callback programs plus MUST_ACCEPT controls, and checks them
# in per-seed per-family batches via `pionc check --json`.
#
# Usage:
#   sh scripts/fuzz-check-soundness.sh [flags] <pionc> [num_seeds=5] [start_seed=1] [cases_per_seed=24]
#
# Flags (may appear in any order before <pionc>):
#   --include-known-xfail  Run known unfixed xfail cases (18 cases from #1630/#1636)
#   --strict-xfail         Implies --include-known-xfail; exit non-zero if any xfail XPASSes
#   --exhaustive           Run every template across selected families (default num_seeds=1)
#   --timeout <sec>        Per-subprocess timeout in seconds (default: 60)
#
# Environment:
#   PION_FUZZ_INCLUDE_KNOWN_XFAIL=1|0  Run known unfixed xfail cases (default: 0)
set -eu

INCLUDE_XFAIL="${PION_FUZZ_INCLUDE_KNOWN_XFAIL:-0}"
STRICT_XFAIL="0"
EXHAUSTIVE="0"
TIMEOUT=""

case "$INCLUDE_XFAIL" in
  0|1) ;;
  *)
    echo "fuzz-check-soundness.sh: invalid PION_FUZZ_INCLUDE_KNOWN_XFAIL='$INCLUDE_XFAIL' (expected 0 or 1)" >&2
    exit 2
    ;;
esac

usage() {
  echo "usage: fuzz-check-soundness.sh [--include-known-xfail] [--strict-xfail] [--exhaustive] [--timeout <sec>] <pionc> [num_seeds=5] [start_seed=1] [cases_per_seed=24]" >&2
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --include-known-xfail)
      INCLUDE_XFAIL="1"
      shift
      ;;
    --strict-xfail)
      INCLUDE_XFAIL="1"
      STRICT_XFAIL="1"
      shift
      ;;
    --exhaustive)
      EXHAUSTIVE="1"
      shift
      ;;
    --timeout)
      if [ "$#" -lt 2 ]; then
        echo "fuzz-check-soundness.sh: --timeout requires a value" >&2
        usage
        exit 2
      fi
      TIMEOUT="$2"
      shift 2
      ;;
    --timeout=*)
      TIMEOUT="${1#--timeout=}"
      shift
      ;;
    --)
      shift
      break
      ;;
    -*)
      echo "fuzz-check-soundness.sh: unknown flag '$1'" >&2
      usage
      exit 2
      ;;
    *)
      break
      ;;
  esac
done

if [ "$#" -lt 1 ] || [ "$#" -gt 4 ]; then
  usage
  exit 2
fi

PIONC="$1"
NUM_SEEDS="${2:-}"
START_SEED="${3:-1}"
CASES="${4:-24}"

ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
GEN="$ROOT_DIR/scripts/fuzz-check-soundness.py"

# shellcheck source=scripts/python.sh
. "$ROOT_DIR/scripts/python.sh"
pion_python_init

set -- "$GEN" --pionc "$PIONC" --start-seed "$START_SEED" --cases "$CASES"
if [ -n "$NUM_SEEDS" ]; then
  set -- "$@" --num-seeds "$NUM_SEEDS"
fi
if [ "$INCLUDE_XFAIL" = "1" ]; then
  set -- "$@" --include-known-xfail
fi
if [ "$STRICT_XFAIL" = "1" ]; then
  set -- "$@" --strict-xfail
fi
if [ "$EXHAUSTIVE" = "1" ]; then
  set -- "$@" --exhaustive
fi
if [ -n "$TIMEOUT" ]; then
  set -- "$@" --timeout "$TIMEOUT"
fi

exec "$PION_PY3" -S "$@"
