#!/bin/sh
# CI: fetch the pinned Zig (the PyPI `ziglang` wheel: a fast CDN, sha256
# verified, cached in $PION_CI_ZIG_DIR) and run tests/e2e/cross_toolchain with
# it on a Linux host (SPEC.md §6.1): the host-arch `-gnu.2.28` and `-musl`
# executables are built, checked and run, and their float output is compared
# with the native build. Only the Linux and Windows (MinGW) parts of Zig's
# libc tree are unpacked.
# Zig's own cache ($ZIG_GLOBAL_CACHE_DIR: the musl / MinGW / compiler-rt
# libraries it builds) keys its inputs on inode numbers, so a copy restored by
# actions/cache always misses, even at the same path with the same mtimes.
# CI therefore caches $PION_CI_ZIG_DIR (the unpacked distribution) and, with
# $PION_CI_ZIG_LIBCACHE set, the libraries Zig builds as plain files
# (scripts/ci-zig-libcache.py: a `zig` shim that links from them with
# -nostdlib, verified byte-for-byte against Zig's own link when an entry is
# made); Zig's cache itself lives beside ($PION_CI_ZIG_DIR-global), per job.
#   default runs the E2E (Linux x86_64 E2E shard 1; Linux ARM64 bootstrap).
#   --prepare <dir> [--warm-linux] builds tests/e2e/cross_toolchain/app for
#     this host's Windows target (amd64_win on x86_64, arm64_win on ARM64)
#     into <dir> for tests/e2e/cross_toolchain/run_windows_artifacts.sh on a
#     Windows host (CI: the Linux x86_64 and ARM64 bootstrap jobs; the
#     Windows jobs run the executables); with --warm-linux it also builds, in
#     the same parallel build, every libc the E2E needs on this host into
#     Zig's cache.
# Time bounds (CI): a cold MinGW build is ~40 s (up to ~95 s on a slow
# runner). PION_CI_ZIG_MISS=skip (pull requests) never builds a library: a
# link whose libraries are cached under other linker flags (pionc changed its
# link line) links from them and must pass; any other cache miss ends the
# step as SKIPPED. PION_CI_ZIG_DEADLINE=<epoch seconds>
# is when the job must be done with Zig (the steps after it fit in the rest
# of the job's time limit): a cold library build starts only until 45 s
# before it (PION_CI_ZIG_START_BY), and the step is killed at it; killed
# after a cold build in this job (the cache is still filling: the next run
# continues from the entries stored so far) it is SKIPPED, otherwise it
# fails.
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
# Canonical (no trailing slashes) so "$CACHE-global" is a sibling.
CACHE="$(CDPATH= cd -- "$CACHE" && pwd)"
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
export ZIG_GLOBAL_CACHE_DIR="$CACHE-global"
mkdir -p "$ZIG_GLOBAL_CACHE_DIR"
# Cold library builds of this job ($CACHE-global is not cached: per job).
PION_CI_ZIG_COLD_MARK="$ZIG_GLOBAL_CACHE_DIR/.cold-builds"
export PION_CI_ZIG_COLD_MARK
if [ -n "${PION_CI_ZIG_DEADLINE:-}" ]; then
  : "${PION_CI_ZIG_START_BY:=$(( PION_CI_ZIG_DEADLINE - 45 ))}"
  export PION_CI_ZIG_START_BY
fi
if [ -n "${PION_CI_ZIG_LIBCACHE:-}" ]; then
  mkdir -p "$PION_CI_ZIG_LIBCACHE" "$CACHE-shim"
  # (.new-*: an entry being verified when a step was killed.)
  rm -rf "$PION_CI_ZIG_LIBCACHE/.skipped" "$PION_CI_ZIG_LIBCACHE/.same-libs-failed" "$PION_CI_ZIG_LIBCACHE"/.new-*
  cat > "$CACHE-shim/zig" <<SHIM
#!/bin/sh
case "\$1" in
  cc|c++) exec python3 -I "$ROOT_DIR/scripts/ci-zig-libcache.py" "$ZIG" "$PION_CI_ZIG_LIBCACHE" "\$@" ;;
esac
exec "$ZIG" "\$@"
SHIM
  chmod +x "$CACHE-shim/zig"
  ZIG="$CACHE-shim/zig"
fi
T1=$(date +%s)
echo "zig $("$ZIG" version) ready in $((T1 - T0))s"

# bounded <cmd...>: the command, killed (status 124) at PION_CI_ZIG_DEADLINE.
bounded() {
  if [ -z "${PION_CI_ZIG_DEADLINE:-}" ]; then
    "$@"
    return
  fi
  LEFT=$(( PION_CI_ZIG_DEADLINE - $(date +%s) ))
  [ "$LEFT" -gt 0 ] || return 124
  timeout -k 5 "$LEFT" "$@"
}
# skipped_or_fail <what> <status>: prints the SKIPPED line and returns 0 when
# the step stopped on a cache miss it may not fill, or ran out of time after
# a cold build in this job; otherwise returns the status. A link that failed
# from an entry with the same libraries (scripts/ci-zig-libcache.py: the link
# line changed) is never SKIPPED, whatever another target did.
skipped_or_fail() {
  rm -rf "${PION_CI_ZIG_LIBCACHE:-/nonexistent}"/.new-*
  if [ -f "${PION_CI_ZIG_LIBCACHE:-/nonexistent}/.same-libs-failed" ]; then
    echo "FAIL: $1: $(head -1 "$PION_CI_ZIG_LIBCACHE/.same-libs-failed")" >&2
    [ "$2" != 0 ] || return 1
    return "$2"
  fi
  if [ -f "${PION_CI_ZIG_LIBCACHE:-/nonexistent}/.skipped" ]; then
    echo "SKIPPED: $1 ($(head -1 "$PION_CI_ZIG_LIBCACHE/.skipped"))"
    return 0
  fi
  if [ "$2" = 124 ] && [ -s "$PION_CI_ZIG_COLD_MARK" ]; then
    echo "SKIPPED: $1 (PION_CI_ZIG_DEADLINE reached after $(wc -l < "$PION_CI_ZIG_COLD_MARK" | tr -d ' ') cold library build(s) in this job)"
    return 0
  fi
  [ "$2" != 124 ] || echo "FAIL: $1 still running at PION_CI_ZIG_DEADLINE without a cold library build" >&2
  return "$2"
}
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
  RC=0
  bounded env PION_ZIG="$ZIG" "$PIONC" build --release --target "$TARGETS" --out-dir "$PREP_OUT/build" --json \
    "$ROOT_DIR/tests/e2e/cross_toolchain/app" || RC=$?
  if [ "$RC" != 0 ]; then
    # A cache miss this run may not fill (pull request, or no time left):
    # no executable; the Windows jobs skip running it.
    rm -rf "$PREP_OUT/build"
    MSG="$(skipped_or_fail "zig cross prep" "$RC")" || exit "$RC"
    echo "$MSG"
    echo "$MSG" > "$PREP_OUT/SKIPPED-$WIN"
    exit 0
  fi
  mv "$PREP_OUT/build/xapp-$WIN.exe" "$PREP_OUT/"
  rm -rf "$PREP_OUT/build"
  echo "[SUMMARY] ci-cross-zig --prepare: $TARGETS in $(( $(date +%s) - T0 ))s (setup $((T1 - T0))s)"
  exit 0
fi
RC=0
PION_ZIG="$ZIG" PION_CROSS_E2E_TARGETS="$HOST-gnu.2.28,$HOST-musl" \
  bounded sh "$ROOT_DIR/tests/e2e/cross_toolchain/run_e2e.sh" "$PIONC" || RC=$?
if [ "$RC" != 0 ]; then
  skipped_or_fail "zig cross E2E" "$RC" || exit "$RC"
  exit 0
fi
echo "[SUMMARY] ci-cross-zig: $HOST zig $ZIG_VERSION in $(( $(date +%s) - T0 ))s (setup $((T1 - T0))s)"
