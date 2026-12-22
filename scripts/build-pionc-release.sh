#!/bin/sh
# The one definition of how the pionc that is installed or packaged is built (SPEC.md §6
# "Compiler Fingerprint"): `<driver> build --release` of compiler/src/{core,cli}, run from the
# checkout root with relative inputs, a fresh cache, PION_TARGET / PION_SRC / PION_REGISTRY unset,
# and no --emit-ssa. The link id half of `pion_cli_compiler_id` hashes the linked objects, and
# --emit-ssa builds the whole program as one object instead of one per module: same code, another
# id, so every official path (scripts/build-release.sh, scripts/install.sh, the per-commit
# toolchains of scripts/ci-toolchain.py stage) calls this script and they all agree on
# `cache_fp.front`. scripts/check-invariants.sh rejects such a build anywhere else.
#
# Usage: sh scripts/build-pionc-release.sh <driver pionc> <output> [--ssa <file>]
#   --ssa <file>  also write the --release SSA of compiler/src to <file> (a second build, for
#                 the fixed-point comparison of scripts/build-release.sh; <output> is unaffected)
# Environment: PION_QBE (default out/qbe[.exe]) and PION_RT_LIB (default out/libpionrt_cli.a:
#   pionc links against libpionrt_cli.a).
set -eu

ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
if [ $# -ne 2 ] && [ $# -ne 4 ]; then
  echo "usage: sh scripts/build-pionc-release.sh <driver pionc> <output> [--ssa <file>]" >&2
  exit 2
fi
DRIVER=$1
OUTPUT=$2
SSA=""
if [ $# -eq 4 ]; then
  [ "$3" = "--ssa" ] || { echo "error: unknown option $3" >&2; exit 2; }
  SSA=$4
fi
case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*|*_NT-*) EXE=".exe" ;;
  *) EXE="" ;;
esac
abs() {
  case "$1" in
    /*|[A-Za-z]:*) printf '%s' "$1" ;;
    *) printf '%s/%s' "$(pwd)" "$1" ;;
  esac
}
DRIVER=$(abs "$DRIVER")
OUTPUT=$(abs "$OUTPUT")
[ -z "$SSA" ] || SSA=$(abs "$SSA")
PION_QBE="${PION_QBE:-$ROOT_DIR/out/qbe$EXE}"
PION_RT_LIB="${PION_RT_LIB:-$ROOT_DIR/out/libpionrt_cli.a}"
export PION_QBE PION_RT_LIB
unset PION_TARGET PION_SRC PION_REGISTRY || true

TMP_DIR=$(mktemp -d)
TMP_DIR=$(CDPATH= cd -- "$TMP_DIR" && pwd)  # absolute before the cd below (a relative TMPDIR)
trap 'rm -rf "$TMP_DIR"' EXIT
cd "$ROOT_DIR"
# Other callers (install, CI staging) can overwrite this same output without
# build-release.sh's fixed point and doctor. Only build-release.sh re-stamps it.
if [ "$OUTPUT" = "$ROOT_DIR/out/pionc_release$EXE" ]; then
  rm -f "$ROOT_DIR/out/.release-rev"
fi
PION_NO_PROVENANCE=1 PION_CACHE_DIR="$TMP_DIR/cas" "$DRIVER" build --release -o "$OUTPUT" compiler/src/core compiler/src/cli
if [ -n "$SSA" ]; then
  # Its own cache: the whole-program object of --emit-ssa never meets the delivered one's.
  PION_NO_PROVENANCE=1 PION_CACHE_DIR="$TMP_DIR/cas_ssa" "$DRIVER" build --release --emit-ssa "$SSA" -o "$TMP_DIR/pionc_ssa$EXE" \
    compiler/src/core compiler/src/cli
fi
