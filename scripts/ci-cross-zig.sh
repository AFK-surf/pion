#!/bin/sh
# CI: fetch the pinned Zig (the PyPI `ziglang` wheel: a fast CDN, sha256
# verified, cached in $PION_CI_ZIG_DIR) and run tests/e2e/cross_toolchain with
# it on a Linux host (SPEC.md §6.1): the host-arch `-gnu.2.28` and `-musl`
# executables are built, checked and run, and their float output is compared
# with the native build. Only the Linux parts of Zig's libc tree are unpacked.
# Zig's own cache ($ZIG_GLOBAL_CACHE_DIR: the musl / MinGW / compiler-rt
# libraries it builds) keys its inputs on inode numbers, so a copy restored by
# actions/cache always misses, even at the same path with the same mtimes.
# CI therefore caches only $PION_CI_ZIG_DIR (the unpacked distribution) and
# keeps Zig's cache beside it ($PION_CI_ZIG_DIR-global), rebuilt in each job.
#   default runs the E2E (Linux x86_64 E2E shard 1; Linux ARM64 bootstrap).
#   --prepare <dir> [--warm-linux] builds tests/e2e/cross_toolchain/app for
#     this host's Windows target (amd64_win on x86_64, arm64_win on ARM64)
#     into <dir> for tests/e2e/cross_toolchain/run_windows_artifacts.sh on a
#     Windows host; with --warm-linux it also builds, in the same parallel
#     build, every libc the E2E needs on this host into Zig's cache. Not wired
#     into CI for now: a cold MinGW build is ~40 s (up to ~95 s on a slow
#     runner) of a critical-path job.
# usage: sh scripts/ci-cross-zig.sh [--prepare <dir>] <pionc>
set -eu

PREP_OUT=""
PREP_WARM=0
if [ "${1:-}" = "--prepare" ]; then
  PREP_OUT="${2:?--prepare needs a directory}"
  shift 2
  if [ "${1:-}" = "--warm-linux" ]; then
    PREP_WARM=1
    shift
  fi
fi
PIONC="${1:?usage: ci-cross-zig.sh [--prepare <dir>] <pionc>}"
ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
ZIG_VERSION=0.17.1
CACHE="${PION_CI_ZIG_DIR:-$HOME/.cache/pion-ci-zig}"
mkdir -p "$CACHE"
T0=$(date +%s)

case "$(uname -s):$(uname -m)" in
  Linux:x86_64)
    HOST=amd64_sysv
    URL=https://files.pythonhosted.org/packages/59/e3/2a34676370a11c36b7cd04ffb2439c1089c0530cf4b01408c77cf7f8d9c3/ziglang-0.17.1-py3-none-manylinux_2_12_x86_64.manylinux2010_x86_64.musllinux_1_1_x86_64.whl
    SHA=ea6cc5d87b033cf0aedfbc8f9549a908cae6c50ac31f1698188fa48a74524b54
    ;;
  Linux:aarch64)
    HOST=arm64
    URL=https://files.pythonhosted.org/packages/91/72/bb7c4f098ba3e535fa2ebefd9f26327ba63fb0672562959255cb5dd37aff/ziglang-0.17.1-py3-none-manylinux_2_17_aarch64.manylinux2014_aarch64.musllinux_1_1_aarch64.whl
    SHA=b7c5f02fccd40f89b999ee16a1f5ddced56e6182370f8affe494bcf8a28cf07e
    ;;
  *) echo "[SKIP] ci-cross-zig: no pinned Zig for $(uname -s):$(uname -m)"; exit 0 ;;
esac
DIR="$CACHE/zig-$HOST-$ZIG_VERSION-v2"
ZIG="$DIR/ziglang/zig"
if [ ! -x "$ZIG" ]; then
  WHEEL="$CACHE/zig.whl"
  curl -fsSL --retry 3 --connect-timeout 15 -o "$WHEEL" "$URL"
  GOT="$(sha256sum "$WHEEL" | cut -d' ' -f1)"
  [ "$GOT" = "$SHA" ] || { echo "FAIL: zig wheel sha256 $GOT != $SHA" >&2; exit 1; }
  rm -rf "$DIR.tmp"
  python3 -I - "$WHEEL" "$DIR.tmp" <<'PYEOF'
import re, sys, zipfile
# Linux and Windows (MinGW) targets only: skip other OSes' libc sources and
# headers and libc++.
skip = re.compile(r"^ziglang/lib/(libc/(darwin|wasi|freebsd|netbsd|openbsd)/|libcxx|libcxxabi|libtsan|libc/include/[^/]*(macos|wasm|wasi|freebsd|netbsd|openbsd|haiku|solaris|illumos|dragonfly|serenity)[^/]*/)")
with zipfile.ZipFile(sys.argv[1]) as z:
    for m in z.infolist():
        if m.filename.startswith("ziglang/") and not skip.match(m.filename):
            z.extract(m, sys.argv[2])
PYEOF
  chmod +x "$DIR.tmp/ziglang/zig"
  rm -rf "$DIR"
  mv "$DIR.tmp" "$DIR"
  rm -f "$WHEEL"
fi
export ZIG_GLOBAL_CACHE_DIR="${CACHE%/}-global"
mkdir -p "$ZIG_GLOBAL_CACHE_DIR"
T1=$(date +%s)
echo "zig $("$ZIG" version) ready in $((T1 - T0))s"
if [ -n "$PREP_OUT" ]; then
  mkdir -p "$PREP_OUT"
  case "$HOST" in
    amd64_sysv) WIN=amd64_win; OTHER=arm64 ;;
    *) WIN=arm64_win; OTHER=amd64_sysv ;;
  esac
  HOST_GLIBC="$(getconf GNU_LIBC_VERSION 2>/dev/null | sed -n 's/^glibc \([0-9][0-9]*\.[0-9][0-9]*\).*/\1/p')"
  TARGETS="$WIN"
  if [ "$PREP_WARM" = 1 ]; then
    TARGETS="$TARGETS,$HOST-gnu.2.28,$HOST-gnu.2.31,$HOST-musl,$OTHER"
    [ -z "$HOST_GLIBC" ] || TARGETS="$TARGETS,$HOST-gnu.$HOST_GLIBC"
  fi
  # One parallel multi-target build: the Windows executable the Windows jobs
  # run, plus (--warm-linux) every libc the Linux E2E links.
  PION_ZIG="$ZIG" "$PIONC" build --release --target "$TARGETS" --out-dir "$PREP_OUT/build" --json \
    "$ROOT_DIR/tests/e2e/cross_toolchain/app"
  mv "$PREP_OUT/build/xapp-$WIN.exe" "$PREP_OUT/"
  rm -rf "$PREP_OUT/build"
  echo "[SUMMARY] ci-cross-zig --prepare: $TARGETS in $(( $(date +%s) - T0 ))s (setup $((T1 - T0))s)"
  exit 0
fi
PION_ZIG="$ZIG" PION_CROSS_E2E_TARGETS="$HOST-gnu.2.28,$HOST-musl" \
  sh "$ROOT_DIR/tests/e2e/cross_toolchain/run_e2e.sh" "$PIONC"
echo "[SUMMARY] ci-cross-zig: $HOST zig $ZIG_VERSION in $(( $(date +%s) - T0 ))s (setup $((T1 - T0))s)"
