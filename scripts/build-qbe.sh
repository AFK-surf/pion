#!/bin/sh
set -eu

ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
QBE_DIR="$ROOT_DIR/vendor/qbe"
OUT_BIN="${1:-$ROOT_DIR/out/qbe}"
BUILD_DIR="$ROOT_DIR/out/qbe-build"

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

# Source identity compiled into qbe (`qbe --src-id`): SHA-256 over every
# vendor/qbe/**/*.{c,h} (sorted relative path + content) and config.h. `pionc`
# keys object files on it instead of the binary's content hash, so the same
# sources built by different C compilers share one CAS (SPEC.md "Compiler
# Fingerprint").
QBE_SRC_ID="$("$PION_PY3" - "$QBE_DIR" "$BUILD_DIR/config.h" <<'PYEOF'
import hashlib, os, sys
root, cfg = sys.argv[1], sys.argv[2]
h = hashlib.sha256(b"qbe-src-v1\n")
files = []
for dp, dn, fn in os.walk(root):
    dn.sort()
    for f in fn:
        if f.endswith((".c", ".h")):
            files.append(os.path.relpath(os.path.join(dp, f), root).replace(os.sep, "/"))
for rel in sorted(files):
    data = open(os.path.join(root, rel), "rb").read()
    h.update(("%s %d\n" % (rel, len(data))).encode())
    h.update(data)
data = open(cfg, "rb").read()
h.update(("config.h %d\n" % len(data)).encode())
h.update(data)
sys.stdout.write(h.hexdigest())
PYEOF
)"
QBE_ID_DEF=""
case "$QBE_SRC_ID" in
    *[!0-9a-f]*|"") ;;
    *) [ "${#QBE_SRC_ID}" -eq 64 ] && QBE_ID_DEF="-DPION_QBE_SRC_ID=\"$QBE_SRC_ID\"" ;;
esac

SRCS="main util parse abi cfg mem ssa alias load copy fold gvn gcm simpl ifopt live spill rega emit check \
amd64/targ amd64/sysv amd64/isel amd64/emit amd64/winabi amd64/elf \
arm64/targ arm64/abi arm64/isel arm64/emit arm64/macho \
rv64/targ rv64/abi rv64/isel rv64/emit"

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
PIDS=""
set --
for s in $SRCS; do
    obj="$BUILD_DIR/$s.o"
    set -- "$@" "$obj"
    if [ "$s" = "main" ] && [ -n "$QBE_ID_DEF" ]; then
        "$COMPILE_CC" -std=c99 -O2 "$QBE_ID_DEF" -I"$CONFIG_DIR" -I"$QBE_DIR" -c "$QBE_DIR/$s.c" -o "$obj" &
    else
        "$COMPILE_CC" -std=c99 -O2 -I"$CONFIG_DIR" -I"$QBE_DIR" -c "$QBE_DIR/$s.c" -o "$obj" &
    fi
    PIDS="$PIDS $!"
done
for pid in $PIDS; do
    wait "$pid"
done
cd "$CALLER_DIR"
PATH=$CALLER_PATH

QBE_IS_CL=0
QBE_LINK_FLAGS=""
case "$OS" in
    *MINGW*|*MSYS*|*CYGWIN*|*_NT-*)
        # Windows defaults the main thread to a 1-2 MiB stack (Linux/macOS: 8 MiB);
        # QBE's recursive CFG/SSA/GCM passes on large functions need 16 MiB.
        case "$CC" in
            *clang-cl*|*cl.exe|*cl) QBE_IS_CL=1 ;;
            *)                      QBE_LINK_FLAGS="-Wl,--stack,16777216" ;;
        esac
        ;;
esac

if [ "$QBE_IS_CL" -eq 1 ]; then
    "$CC" -O2 "$@" "/Fe:$OUT_BIN" /link /STACK:16777216
else
    "$CC" -O2 "$@" $QBE_LINK_FLAGS -o "$OUT_BIN"
fi

T1=$(now_ms)
SIZE="$(wc -c < "$OUT_BIN" | tr -d ' ')"
echo "Built $OUT_BIN (default target: $DEFTGT) in $((T1 - T0)) ms, size: $SIZE bytes"
