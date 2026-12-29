#!/bin/sh
# The one definition of how the pionc that is installed or packaged is built (SPEC.md §6
# "Compiler Fingerprint"): `<driver> build --release --strip` of compiler/src/{core,cli}, run from
# the checkout root with relative inputs, a fresh cache, PION_TARGET / PION_SRC / PION_REGISTRY
# unset, and no --emit-ssa. `--strip` only drops the final executable's symbol table and debug info
# (not the hashed .o objects, so `pion_cli_compiler_id` / `cache_fp.front` are unaffected). The link
# id half of `pion_cli_compiler_id` hashes the linked objects, and --emit-ssa builds the whole
# program as one object instead of one per module: same code, another id, so every official path
# (scripts/build-release.sh, scripts/install.sh, the per-commit toolchains of
# scripts/ci-toolchain.py stage) calls this script and they all agree on `cache_fp.front`.
# scripts/check-invariants.sh rejects such a build anywhere else.
#
# Usage: sh scripts/build-pionc-release.sh <driver pionc> <output> [--ssa <file>]
#   --ssa <file>  also write the --release SSA of compiler/src to <file> (a second build, for
#                 the fixed-point comparison of scripts/build-release.sh; <output> is unaffected)
# Environment: PION_QBE (default out/qbe[.exe]), PION_RT_LIB (default out/libpionrt_cli.a:
#   pionc links against libpionrt_cli.a), and optional PION_UNSTRIPPED_OUT (when set, also link
#   an unstripped copy from the same compiled objects for disassembly verification; never packaged).
# Reports the size of <output> on stderr, with a warning when it nears or passes PIONC_SIZE_LIMIT.
# Never a failure: this runs while installing and publishing, after the change has landed.
set -eu

# The same figure as MAX_PIONC_BYTES in scripts/check-invariants.sh (which gates CI's smaller
# bootstrapped compiler): change both together.
PIONC_SIZE_LIMIT=10485760
PIONC_SIZE_LOW_HEADROOM=1048576
report_size() {
  size=$(wc -c < "$OUTPUT" | tr -d ' ')
  left=$((PIONC_SIZE_LIMIT - size))
  sign=""
  tenths=$(((left * 1000 + PIONC_SIZE_LIMIT / 2) / PIONC_SIZE_LIMIT))
  if [ "$left" -lt 0 ]; then
    sign="-"
    tenths=$(((-left * 1000 + PIONC_SIZE_LIMIT / 2) / PIONC_SIZE_LIMIT))
  fi
  line="${OUTPUT##*/}: $size bytes, limit < $PIONC_SIZE_LIMIT, headroom $left bytes ($sign$((tenths / 10)).$((tenths % 10))%)"
  echo "[size-budget] $line" >&2
  [ "$left" -lt "$PIONC_SIZE_LOW_HEADROOM" ] || return 0
  if [ "$left" -le 0 ]; then
    why="at or over the limit"
  else
    why="headroom < $PIONC_SIZE_LOW_HEADROOM"
  fi
  echo "[WARN] [size-budget] ${OUTPUT##*/} $why ($size / $PIONC_SIZE_LIMIT, headroom=$left)" >&2
  if [ "${GITHUB_ACTIONS:-}" = true ]; then
    echo "::warning title=pionc release size::$line" >&2
  fi
}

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
UNSTRIPPED_OUT="${PION_UNSTRIPPED_OUT:-}"
if [ -n "$UNSTRIPPED_OUT" ]; then
  UNSTRIPPED_OUT=$(abs "$UNSTRIPPED_OUT")
  if [ "$UNSTRIPPED_OUT" = "$OUTPUT" ]; then
    echo "error: PION_UNSTRIPPED_OUT must differ from <output>" >&2
    exit 2
  fi
fi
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
PION_NO_PROVENANCE=1 PION_CACHE_DIR="$TMP_DIR/cas" "$DRIVER" build --release --strip -o "$OUTPUT" compiler/src/core compiler/src/cli
if [ -n "$UNSTRIPPED_OUT" ]; then
  mkdir -p "$(dirname -- "$UNSTRIPPED_OUT")"
  # Same cache and inputs without --strip: reuses every compiled .o, differing only in link strip.
  PION_NO_PROVENANCE=1 PION_CACHE_DIR="$TMP_DIR/cas" "$DRIVER" build --release -o "$UNSTRIPPED_OUT" compiler/src/core compiler/src/cli
fi
if [ -n "$SSA" ]; then
  # Its own cache: the whole-program object of --emit-ssa never meets the delivered one's.
  PION_NO_PROVENANCE=1 PION_CACHE_DIR="$TMP_DIR/cas_ssa" "$DRIVER" build --release --emit-ssa "$SSA" -o "$TMP_DIR/pionc_ssa$EXE" \
    compiler/src/core compiler/src/cli
fi
report_size || true
