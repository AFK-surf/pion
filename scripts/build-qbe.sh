#!/bin/sh
set -eu

ROOT_DIR="$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)"
QBE_DIR="$ROOT_DIR/vendor/qbe"
OUT_BIN="${1:-$ROOT_DIR/out/qbe}"
BUILD_DIR="${PION_QBE_BUILD_DIR:-$ROOT_DIR/out/qbe-build}"

if [ "${PION_SKIP_QBE_BUILD:-0}" = "1" ] && [ -x "$OUT_BIN" ] && [ -s "$BUILD_DIR/config.h" ] && [ -s "$BUILD_DIR/main.o" ]; then
    echo "Using pre-built $OUT_BIN (PION_SKIP_QBE_BUILD=1)"
    exit 0
fi

mkdir -p "$(dirname -- "$OUT_BIN")" "$BUILD_DIR"

. "$ROOT_DIR/scripts/python.sh"
pion_python_init

# Generate config.h outside vendor/qbe so the source tree stays clean
OS="$(uname -s)"
ARCH="$(uname -m)"
case "$OS" in
    *Darwin*)
        if [ -n "${MACOSX_DEPLOYMENT_TARGET:-}" ]; then
          MACOSX_DEPLOYMENT_TARGET=$(sh "$ROOT_DIR/scripts/macos-version.sh" "$ARCH")
          export MACOSX_DEPLOYMENT_TARGET
        fi
        case "$ARCH" in
            *arm64*) DEFTGT="T_arm64_apple" ;;
            *)       DEFTGT="T_amd64_apple" ;;
        esac
        ;;
    *MINGW*|*MSYS*|*CYGWIN*|*_NT-*)
        # MSYS2's own runtime is x86_64 (emulated on ARM64 hosts), so its
        # `uname -m` cannot tell: the toolchain in use decides.
        . "$ROOT_DIR/scripts/win-arch.sh"
        ARCH="$(pion_win_arch "${CC:-}")"
        case "$ARCH" in
            *aarch64*|*arm64*|*ARM64*) DEFTGT="T_arm64_win" ;;
            *)                         DEFTGT="T_amd64_win" ;;
        esac
        ;;
    *)
        case "$ARCH" in
            *aarch64*|*arm64*) DEFTGT="T_arm64" ;;
            *riscv64*)         DEFTGT="T_rv64" ;;
            *)                 DEFTGT="T_amd64_sysv" ;;
        esac
        ;;
esac
printf '#define Deftgt %s\n' "$DEFTGT" > "$BUILD_DIR/config.h"

if [ -z "${CC:-}" ]; then
    case "$OS" in
        *Darwin*) CC="clang" ;;
        *MINGW*|*MSYS*|*CYGWIN*|*_NT-*)
            if command -v gcc >/dev/null 2>&1; then CC="gcc"; else CC="clang"; fi ;;
        *)
            if command -v cc >/dev/null 2>&1; then
                CC="cc"
            elif command -v clang >/dev/null 2>&1; then
                CC="clang"
            else
                CC="gcc"
            fi
            ;;
    esac
fi
T0=$(now_ms)

SRCS="main util parse abi cfg mem ssa alias load copy fold gvn gcm simpl ifopt live spill postopt rega emit check \
amd64/targ amd64/sysv amd64/isel amd64/emit amd64/winabi amd64/elf \
arm64/targ arm64/abi arm64/isel arm64/emit arm64/macho \
rv64/targ rv64/abi rv64/isel rv64/emit"

# Keep the qbe-src-v1 framing and clean LF checkout identities. Hash the
# compile list and its local headers, independent of untracked files and
# checkout line endings. main.c includes "config.h" from the build directory.
QBE_SRC_ID="$("$PION_PY3" - "$QBE_DIR" "$BUILD_DIR/config.h" "$SRCS" <<'PYEOF'
import hashlib, os, posixpath, re, sys
root, cfg, sources = sys.argv[1:]
if os.path.exists(os.path.join(root, "config.h")):
    sys.exit("vendor/qbe/config.h would shadow the generated config.h")
files = [s + ".c" for s in sources.split()]
files.extend(["all.h", "ops.h", "amd64/all.h", "arm64/all.h", "rv64/all.h"])
h = hashlib.sha256(b"qbe-src-v1\n")
for rel in sorted(files) + ["config.h"]:
    with open(cfg if rel == "config.h" else os.path.join(root, rel), "rb") as f:
        data = f.read().replace(b"\r\n", b"\n")
    # Check quoted includes relative to the including file only. The sole
    # exception is main.c including the generated config.h.
    # Reject unlisted inputs before publishing an incomplete identity.
    for header in re.findall(rb'^[ \t]*#[ \t]*include[ \t]*"([^"]+)"', data, re.M):
        name = os.fsdecode(header)
        local = posixpath.normpath(posixpath.join(posixpath.dirname(rel), name))
        if local == "config.h" and rel == "main.c":
            continue
        if local not in files:
            sys.exit(f"{rel}: unlisted QBE include {name!r}; update the source ID list")
    h.update(("%s %d\n" % (rel, len(data))).encode())
    h.update(data)
sys.stdout.write(h.hexdigest())
PYEOF
)"
QBE_ID_DEF=""
case "$QBE_SRC_ID" in
    *[!0-9a-f]*|"") ;;
    *) [ "${#QBE_SRC_ID}" -eq 64 ] && QBE_ID_DEF="-DPION_QBE_SRC_ID=\"$QBE_SRC_ID\"" ;;
esac

mkdir -p "$BUILD_DIR/amd64" "$BUILD_DIR/arm64" "$BUILD_DIR/rv64"

# Compile from the checkout so __FILE__ and assert use repo-relative paths.
# Keep relative CC and PATH entries (including empty ones) caller-relative.
CALLER_DIR=$PWD
CALLER_PATH=$PATH
COMPILE_CC=$CC
if [ "$PWD" != "$ROOT_DIR" ]; then
    case "$CC" in
        /*|[A-Za-z]:*) ;;
        */*) COMPILE_CC="$PWD/$CC" ;;
    esac
    rest=$PATH:
    # shellcheck disable=SC2123 # Rebuild PATH with caller-relative entries resolved.
    PATH=
    while [ -n "$rest" ]; do
        dir=${rest%%:*}
        rest=${rest#*:}
        case "$dir" in /*) ;; *) dir="$PWD/$dir" ;; esac
        PATH=${PATH:+$PATH:}$dir
    done
    cd "$ROOT_DIR"
fi
QBE_DIR=${QBE_DIR#"$ROOT_DIR"/}
CONFIG_DIR=${BUILD_DIR#"$ROOT_DIR"/}
# Compile in batches of at most QBE_JOBS background jobs (PION_QBE_JOBS
# overrides it), waiting for each batch and checking every exit status.
# MSYS2 / Cygwin: 8 at a time, since a fan-out of all 35 compilers there
# (emulated on Windows ARM64) once left the script exiting 0 with no qbe.exe.
# Elsewhere all at once: batches of 8 cost ~15% on a 4-core Linux runner.
# shellcheck disable=SC2086 # split the source list on purpose
set -- $SRCS
case "$OS" in
    *MINGW*|*MSYS*|*CYGWIN*|*_NT-*) QBE_JOBS=${PION_QBE_JOBS:-8} ;;
    *Darwin*)
        # Bound clang fan-out on 3-core macOS runners (avoids 35-process storms
        # alongside test-runtime.sh's concurrent runtime builds).
        _qbe_ncpu="$(sysctl -n hw.logicalcpu 2>/dev/null || echo 4)"
        case "$_qbe_ncpu" in ""|*[!0-9]*|0*) _qbe_ncpu=4 ;; esac
        _qbe_def=$((_qbe_ncpu * 2))
        [ "$_qbe_def" -gt 8 ] && _qbe_def=8
        [ "$_qbe_def" -lt 2 ] && _qbe_def=2
        QBE_JOBS=${PION_QBE_JOBS:-$_qbe_def}
        ;;
    *)                              QBE_JOBS=${PION_QBE_JOBS:-$#} ;;
esac
case "$QBE_JOBS" in
    ""|*[!0-9]*|0*) echo "FAIL: build-qbe.sh: PION_QBE_JOBS must be a positive integer without leading zeros (got '$QBE_JOBS')" >&2; exit 1 ;;
esac
# More jobs than sources is one batch; a long number would overflow `[ -ge ]`.
if [ "${#QBE_JOBS}" -gt 4 ] || [ "$QBE_JOBS" -gt "$#" ]; then
    QBE_JOBS=$#
fi
QBE_ARCH_FLAGS=""
case "$OS:$ARCH" in
    Linux:x86_64|Linux:amd64)
        case "$COMPILE_CC" in
            *clang-cl*|*cl.exe|*cl) ;;
            *)
                if printf 'int x;\n' | "$COMPILE_CC" -Werror -march=x86-64 -x c -c - -o /dev/null 2>/dev/null; then
                    QBE_ARCH_FLAGS="-march=x86-64"
                fi
                ;;
        esac
        ;;
esac
PIDS=""
NJOBS=0
qbe_wait_batch() {
    failed=""
    for job in $PIDS; do
        wait "${job%%:*}" || failed="$failed ${job#*:}.c"
    done
    PIDS=""
    NJOBS=0
    if [ -n "$failed" ]; then
        echo "FAIL: build-qbe.sh: compiling$failed failed" >&2
        exit 1
    fi
}
set --
for s in $SRCS; do
    obj="$BUILD_DIR/$s.o"
    set -- "$@" "$obj"
    rm -f "$obj"
    if [ "$s" = "main" ] && [ -n "$QBE_ID_DEF" ]; then
        # shellcheck disable=SC2086 # Split the optional baseline arch flag.
        "$COMPILE_CC" -std=c99 -O2 $QBE_ARCH_FLAGS -fno-ident "$QBE_ID_DEF" -I"$CONFIG_DIR" -I"$QBE_DIR" -c "$QBE_DIR/$s.c" -o "$obj" &
    else
        # shellcheck disable=SC2086 # Split the optional baseline arch flag.
        "$COMPILE_CC" -std=c99 -O2 $QBE_ARCH_FLAGS -fno-ident -I"$CONFIG_DIR" -I"$QBE_DIR" -c "$QBE_DIR/$s.c" -o "$obj" &
    fi
    PIDS="$PIDS $!:$s"
    NJOBS=$((NJOBS + 1))
    if [ "$NJOBS" -ge "$QBE_JOBS" ]; then
        qbe_wait_batch
    fi
done
qbe_wait_batch
cd "$CALLER_DIR"
PATH=$CALLER_PATH
for obj in "$@"; do
    [ -s "$obj" ] || { echo "FAIL: build-qbe.sh: $obj missing after its compile exited 0" >&2; exit 1; }
done

QBE_IS_CL=0
QBE_LINK_FLAGS=""
case "$OS" in
    *MINGW*|*MSYS*|*CYGWIN*|*_NT-*)
        # Windows defaults the main thread to a 1-2 MiB stack (Linux/macOS: 8 MiB);
        # QBE's recursive CFG/SSA/GCM passes on large functions need 16 MiB.
        case "$CC" in
            *clang-cl*|*cl.exe|*cl) QBE_IS_CL=1 ;;
            *zig*)                  QBE_LINK_FLAGS="-Wl,--stack,16777216" ;;
            *)                      QBE_LINK_FLAGS="-Wl,--stack,16777216 -Wl,--no-insert-timestamp" ;;
        esac
        ;;
esac

# The file the link writes: cl appends .exe to an /Fe: name without an extension.
QBE_OUT=$OUT_BIN
if [ "$QBE_IS_CL" -eq 1 ]; then
    case "${OUT_BIN##*/}" in *.*) ;; *) QBE_OUT="$OUT_BIN.exe" ;; esac
fi
rm -f "$QBE_OUT"
if [ "$QBE_IS_CL" -eq 1 ]; then
    "$CC" -O2 "$@" "/Fe:$QBE_OUT" /link /Brepro /STACK:16777216
else
    # shellcheck disable=SC2086 # Split the fixed list of compiler/linker flags.
    "$CC" -O2 $QBE_ARCH_FLAGS "$@" $QBE_LINK_FLAGS -o "$QBE_OUT"
fi
[ -s "$QBE_OUT" ] || { echo "FAIL: build-qbe.sh: $QBE_OUT missing after link" >&2; exit 1; }

T1=$(now_ms)
SIZE="$(wc -c < "$QBE_OUT" | tr -d ' ')"
echo "Built $QBE_OUT (default target: $DEFTGT, -j $QBE_JOBS) in $((T1 - T0)) ms, size: $SIZE bytes"
