#!/bin/sh
# Build the profiling runtime (SPEC.md §5.9): <out>/libpionrt_prof.a = pion_rt.c with
# -DPION_PROF=1 -DPION_RT_CORE_ONLY (pion_rt_prof.o) + -DPION_RT_IO_ONLY (pion_io_prof.o)
# + pion_prof.c + pion_math.c (the libm wrappers, their own member), and <out>/libpionrt_cli_prof.a (the same plus <out>/pion_cli.o,
# when scripts/build-runtime.sh --cli left one there). One definition of its flags for
# scripts/build-release.sh (every release package carries it) and scripts/install.sh.
# Usage: sh scripts/build-prof-rt.sh --out-dir <dir> [--optional]
#   --optional  a failed build is a warning (`--profile` then builds it on demand), not an error
# Environment: CC (default cc; clang on macOS).
set -eu

ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
OUT_DIR=""
OPTIONAL=0
while [ $# -gt 0 ]; do
  case "$1" in
    --out-dir) OUT_DIR=$2; shift 2 ;;
    --optional) OPTIONAL=1; shift ;;
    *) echo "error: unknown option $1" >&2; exit 2 ;;
  esac
done
[ -n "$OUT_DIR" ] || { echo "usage: sh scripts/build-prof-rt.sh --out-dir <dir> [--optional]" >&2; exit 2; }
mkdir -p "$OUT_DIR"

UNAME_S=$(uname -s)
UNAME_M=$(uname -m)
case "$UNAME_S" in
  Darwin)
    CC_BIN="${CC:-clang}"
    if [ -n "${MACOSX_DEPLOYMENT_TARGET:-}" ]; then
      MACOSX_DEPLOYMENT_TARGET=$(sh "$ROOT_DIR/scripts/macos-version.sh" "$UNAME_M")
      export MACOSX_DEPLOYMENT_TARGET
    fi
    ;;
  *) CC_BIN="${CC:-cc}" ;;
esac
FLAGS="-fno-omit-frame-pointer"
if "$CC_BIN" -mno-omit-leaf-frame-pointer -x c -c /dev/null -o /dev/null 2>/dev/null; then
  FLAGS="$FLAGS -mno-omit-leaf-frame-pointer"
fi
case "$UNAME_S:$UNAME_M" in
  Linux:aarch64|Linux:arm64) FLAGS="$FLAGS -mbranch-protection=none" ;;
  Linux:x86_64|Linux:amd64)
    if printf 'int x;\n' | "$CC_BIN" -Werror -march=x86-64 -x c -c - -o /dev/null 2>/dev/null; then
      FLAGS="$FLAGS -march=x86-64"
    fi
    ;;
esac
case "$UNAME_S" in
  MINGW*|MSYS*|CYGWIN*|*_NT-*) ;;
  *) FLAGS="$FLAGS -fPIC" ;;
esac

pion_ar() {
  if [ "$UNAME_S" = "Darwin" ]; then
    ZERO_AR_DATE=1 ar rcs "$@"
  else
    ar rcsD "$@"
  fi
}

# Publish only after all three compilers and both archives have succeeded.
remove_outputs() {
  rm -f "$OUT_DIR/libpionrt_prof.a" "$OUT_DIR/libpionrt_cli_prof.a" \
    "$OUT_DIR/pion_rt_prof.o" "$OUT_DIR/pion_io_prof.o" "$OUT_DIR/pion_prof.o" "$OUT_DIR/pion_math_prof.o"
}
remove_outputs
WORK_DIR=$(mktemp -d)
cleanup() {
  trap '' INT TERM HUP
  wait || true
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

BP_JOBS=0
case "${PION_RT_JOBS:-}" in
  ""|*[!0-9]*) ;;
  *)
    _bp_j="$PION_RT_JOBS"
    while [ "${_bp_j#0}" != "$_bp_j" ]; do _bp_j="${_bp_j#0}"; done
    if [ -n "$_bp_j" ] && [ "${#_bp_j}" -le 6 ]; then
      BP_JOBS="$_bp_j"
    fi
    ;;
esac

JOBS=""
ACTIVE=0
ALL_OBJS=""
failed=0
compile_unit() {
  src=$1
  obj=$2
  shift 2
  ALL_OBJS="$ALL_OBJS $obj"
  if [ "$BP_JOBS" -eq 1 ]; then
    # shellcheck disable=SC2086
    "$CC_BIN" -std=c11 -O2 -g0 "$@" -DPION_PROF=1 $FLAGS -Wall -Wextra -Werror \
      -c "$ROOT_DIR/runtime/$src.c" -o "$WORK_DIR/$obj.o" >"$WORK_DIR/$obj.log" 2>&1 || failed=1
    return 0
  fi
  if [ "$BP_JOBS" -gt 1 ] && [ "$ACTIVE" -ge "$BP_JOBS" ]; then
    _head="${JOBS%% *}"
    case "$JOBS" in
      *" "*) JOBS="${JOBS#* }" ;;
      *) JOBS="" ;;
    esac
    ACTIVE=$((ACTIVE - 1))
    wait "${_head%%:*}" || failed=1
  fi
  # shellcheck disable=SC2086
  "$CC_BIN" -std=c11 -O2 -g0 "$@" -DPION_PROF=1 $FLAGS -Wall -Wextra -Werror \
    -c "$ROOT_DIR/runtime/$src.c" -o "$WORK_DIR/$obj.o" >"$WORK_DIR/$obj.log" 2>&1 &
  JOBS="${JOBS:+$JOBS }$!:$obj"
  ACTIVE=$((ACTIVE + 1))
}
compile_unit pion_rt pion_rt_prof -DPION_RT_CORE_ONLY -ffp-contract=off
compile_unit pion_rt pion_io_prof -DPION_RT_IO_ONLY -ffp-contract=off
compile_unit pion_prof pion_prof
compile_unit pion_math pion_math_prof -ffp-contract=off
case "$UNAME_S" in
  MINGW*|MSYS*|CYGWIN*|*_NT-*) compile_unit pion_cli_link_id pion_cli_link_id ;;
esac

for job in $JOBS; do
  wait "${job%%:*}" || failed=1
done
for obj in $ALL_OBJS; do
  cat "$WORK_DIR/$obj.log" >&2
done

archive_prof() {
  set -- "$WORK_DIR/pion_rt_prof.o" "$WORK_DIR/pion_io_prof.o" "$WORK_DIR/pion_prof.o" "$WORK_DIR/pion_math_prof.o"
  pion_ar "$WORK_DIR/libpionrt_prof.a" "$@" || return 1
  if [ -f "$OUT_DIR/pion_cli.o" ]; then
    if [ -f "$WORK_DIR/pion_cli_link_id.o" ]; then
      set -- "$@" "$WORK_DIR/pion_cli_link_id.o"
    fi
    pion_ar "$WORK_DIR/libpionrt_cli_prof.a" "$@" "$OUT_DIR/pion_cli.o" || return 1
  fi
  if [ "$UNAME_S" = Darwin ]; then
    sh "$ROOT_DIR/scripts/build-runtime.sh" --zero-symdef-padding "$WORK_DIR"/*.a || return 1
  fi
  mv "$WORK_DIR"/*.o "$WORK_DIR"/*.a "$OUT_DIR/"
}
if [ "$failed" -ne 0 ] || ! archive_prof; then
  remove_outputs
  if [ "$OPTIONAL" -eq 1 ]; then
    echo "warning: optional libpionrt_prof.a build failed; --profile will build on demand" >&2
  else
    echo "FAIL: libpionrt_prof.a build failed" >&2
    exit 1
  fi
fi
