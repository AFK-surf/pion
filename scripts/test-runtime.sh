#!/bin/sh
set -eu

ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
OUT_DIR="$ROOT_DIR/out"
RT_DIR="$ROOT_DIR/runtime"
. "$ROOT_DIR/scripts/need-built.sh"

HOST_OS=$(uname -s)
HOST_ARCH=$(uname -m)
case "$HOST_OS:$HOST_ARCH" in
    Darwin:arm64|Darwin:aarch64) HOST_QBE_TGT=arm64_apple ;;
    Darwin:x86_64|Darwin:amd64) HOST_QBE_TGT=amd64_apple ;;
    Linux:aarch64|Linux:arm64) HOST_QBE_TGT=arm64 ;;
    Linux:riscv64) HOST_QBE_TGT=rv64 ;;
    *) HOST_QBE_TGT=amd64_sysv ;;
esac

# Bypass macOS /usr/bin/{cc,clang,ar,strip,ld,git} xcrun shims (~17ms/call).
if [ "$HOST_OS" = "Darwin" ]; then
    _xc_dirs=""
    for _xc_tool in clang git; do
        _xc_p="$(xcrun --find "$_xc_tool" 2>/dev/null || true)"
        if [ -n "$_xc_p" ]; then
            _xc_d="$(dirname -- "$_xc_p")"
            case ":$_xc_dirs:$PATH:" in
                *":$_xc_d:"*) ;;
                *) _xc_dirs="${_xc_dirs:+$_xc_dirs:}$_xc_d" ;;
            esac
        fi
    done
    if [ -n "$_xc_dirs" ]; then
        export PATH="$_xc_dirs:$PATH"
    fi
    if [ -z "${SDKROOT:-}" ]; then
        _xc_sdk="$(xcrun --show-sdk-path 2>/dev/null || true)"
        if [ -n "$_xc_sdk" ]; then
            export SDKROOT="$_xc_sdk"
        fi
    fi
fi

CC="${CC:-clang}"
mkdir -p "$OUT_DIR"

DARWIN_MIN_FLAG=""
if [ "$HOST_OS" = "Darwin" ]; then
    _darwin_ver=$(sh "$ROOT_DIR/scripts/macos-version.sh" "$HOST_ARCH")
    DARWIN_MIN_FLAG="-mmacosx-version-min=$_darwin_ver"
fi

MODE="all"
STEP_NAME=""
if [ "${1:-}" = "--prep-only" ]; then
    MODE="prep"
elif [ "${1:-}" = "--step" ]; then
    MODE="step"
    STEP_NAME="${2:?usage: test-runtime.sh --step tsan|asan|smoke}"
elif [ $# -gt 0 ]; then
    echo "usage: test-runtime.sh [--prep-only | --step tsan|asan|smoke]" >&2
    exit 2
fi

# These tests crash on purpose, and macOS would write a report for each crash.
if [ "$HOST_OS" = "Darwin" ] && [ "${PION_NO_CRASH_REPORT:-}" != 1 ]; then
    . "$ROOT_DIR/scripts/no-crash-report.sh"
    no_crash_report_exec "$OUT_DIR" sh "$ROOT_DIR/scripts/test-runtime.sh" "$@"
fi

check_darwin() {
    if "$CC" --version 2>/dev/null | grep -qi 'apple clang'; then
        if [ -z "${PION_RT_EXTRA_CFLAGS:-}" ] && [ -f "$OUT_DIR/pion_rt.o" ] && [ -f "$OUT_DIR/pion_io.o" ]; then
            _COLD_RT="$OUT_DIR/pion_rt.o"
            _COLD_IO="$OUT_DIR/pion_io.o"
            _COLD_TMP=0
        else
            _PF_DARWIN="$(CC="$CC" PION_RT_EXTRA_CFLAGS="" sh "$ROOT_DIR/scripts/build-runtime.sh" --print-flags)"
            _COLD_RT="$OUT_DIR/pion_rt_cold_check.o"
            _COLD_IO="$OUT_DIR/pion_io_cold_check.o"
            _COLD_TMP=1
            set -f
            # shellcheck disable=SC2086
            "$CC" $_PF_DARWIN -DPION_RT_CORE_ONLY -c "$RT_DIR/pion_rt.c" -o "$_COLD_RT"
            # shellcheck disable=SC2086
            "$CC" $_PF_DARWIN -DPION_RT_IO_ONLY -c "$RT_DIR/pion_rt.c" -o "$_COLD_IO"
            set +f
        fi
        for _COLD_PAIR in "pion_rt.o:$_COLD_RT" "pion_io.o:$_COLD_IO"; do
            _COLD_NAME="${_COLD_PAIR%%:*}"
            _COLD_OBJ="${_COLD_PAIR#*:}"
            _COLD_SYMS="$(nm "$_COLD_OBJ" | grep -c '\.cold\.' || true)"
            if [ "${_COLD_SYMS:-0}" -ne 0 ]; then
                [ "$_COLD_TMP" -eq 1 ] && rm -f "$_COLD_RT" "$_COLD_IO"
                echo "FAIL: Darwin $_COLD_NAME still emitted ${_COLD_SYMS} .cold.* symbols under canonical flags" >&2
                exit 1
            fi
        done
        [ "$_COLD_TMP" -eq 1 ] && rm -f "$_COLD_RT" "$_COLD_IO"
        if command -v otool >/dev/null 2>&1; then
            _CHK_RT="$(otool -rv "$OUT_DIR/pion_rt.o" | grep -c '___stack_chk_fail' || true)"
            _CHK_IO="$(otool -rv "$OUT_DIR/pion_io.o" | grep -c '___stack_chk_fail' || true)"
            _CHK_REFS=$(( ${_CHK_RT:-0} + ${_CHK_IO:-0} ))
            if [ "${_CHK_REFS:-0}" -lt 10 ]; then
                echo "FAIL: Darwin pion_rt.o + pion_io.o lost default stack protection (___stack_chk_fail relocs=${_CHK_REFS:-0})" >&2
                exit 1
            fi
        fi
    fi
}

build_hooks_archive() {
CC="$CC" PION_RT_EXTRA_CFLAGS="$_EXTRA_HOOK_FLAGS" \
    sh "$ROOT_DIR/scripts/build-runtime.sh" --rt-lib "$OUT_DIR/libpionrt_hooks.a" --no-size-gate
need_built build-runtime.sh "$OUT_DIR/libpionrt_hooks.a"
"$CC" -std=c11 -O2 -Wall -Wextra -Werror ${DARWIN_MIN_FLAG:+$DARWIN_MIN_FLAG} -I"$RT_DIR" \
    "$RT_DIR/test_alloc_hooks.c" "$OUT_DIR/libpionrt_hooks.a" -lm -lpthread -o "$OUT_DIR/test_alloc_hooks_archive"
}

check_glob() {
# Verify globbing stays disabled for both build-runtime.sh and the real bootstrap.sh CLI rebuild path.
_GLOB_DIR="$PREP_DIR/rt_extra_glob_test"
mkdir -p "$_GLOB_DIR/repo/scripts" "$_GLOB_DIR/repo/out"
printf '/* ok */\n' > "$_GLOB_DIR/hooks[1].h"
printf '#error glob expanded hooks[1].h to hooks1.h\n' > "$_GLOB_DIR/hooks1.h"
ln -s "$ROOT_DIR/scripts/bootstrap.sh" "$_GLOB_DIR/repo/scripts/bootstrap.sh"
ln -s "$ROOT_DIR/scripts/build-runtime.sh" "$_GLOB_DIR/repo/scripts/build-runtime.sh"
ln -s "$ROOT_DIR/scripts/macos-version.sh" "$_GLOB_DIR/repo/scripts/macos-version.sh"
ln -s "$ROOT_DIR/scripts/toolchain.sh" "$_GLOB_DIR/repo/scripts/toolchain.sh"
ln -s "$ROOT_DIR/scripts/python.sh" "$_GLOB_DIR/repo/scripts/python.sh"
ln -s "$ROOT_DIR/scripts/win-arch.sh" "$_GLOB_DIR/repo/scripts/win-arch.sh"
ln -s "$ROOT_DIR/scripts/need-built.sh" "$_GLOB_DIR/repo/scripts/need-built.sh"
ln -s "$ROOT_DIR/runtime" "$_GLOB_DIR/repo/runtime"
printf '#!/bin/sh\nexit 0\n' > "$_GLOB_DIR/repo/out/qbe"
printf '#!/bin/sh\nexit 99\n' > "$_GLOB_DIR/fake_stage0"
chmod +x "$_GLOB_DIR/repo/out/qbe" "$_GLOB_DIR/fake_stage0"
(
    cd "$_GLOB_DIR"
    CC="$CC" PION_RT_EXTRA_CFLAGS='-I. -include hooks[1].h' \
        sh "$ROOT_DIR/scripts/build-runtime.sh" --rt-lib "$_GLOB_DIR/repo/out/libpionrt.a" --no-size-gate
    need_built build-runtime.sh "$_GLOB_DIR/repo/out/libpionrt.a"
    set +e
    CC="$CC" PION_SKIP_QBE_BUILD=1 PION_SKIP_RT_TEST=1 \
        PION_STAGE0_BIN="$_GLOB_DIR/fake_stage0" \
        PION_RT_EXTRA_CFLAGS='-I. -include hooks[1].h' \
        sh "$_GLOB_DIR/repo/scripts/bootstrap.sh" >/dev/null 2>&1
    _BS_RC=$?
    set -e
    if [ ! -f "$_GLOB_DIR/repo/out/libpionrt_cli.a" ]; then
        echo "FAIL: bootstrap.sh CLI rebuild failed under glob-sensitive PION_RT_EXTRA_CFLAGS (rc=$_BS_RC)" >&2
        exit 1
    fi
)
}

# libpionrt_cli.a links `pionc` on its own, SIMD kernels included (`pionc`
# calls pion_simd_find_str): a hand-written Stage 0 link passes no
# libpionrt_simd.a. A custom --rt-lib/--cli-lib build writes no
# libpionrt_simd.a nobody asked for, and libpionrt.a stays pion_rt.o +
# pion_io.o + pion_math.o + pion_budget_stub.o, byte for byte the archive step 1 built.
check_cli_simd() {
_CS_DIR="$PREP_DIR/cli_simd"
mkdir -p "$_CS_DIR"
CC="$CC" sh "$ROOT_DIR/scripts/build-runtime.sh" --rt-lib "$_CS_DIR/libpionrt.a" \
    --cli-lib "$_CS_DIR/libpionrt_cli.a" --no-size-gate
need_built build-runtime.sh "$_CS_DIR/libpionrt.a" "$_CS_DIR/libpionrt_cli.a"
if [ -e "$_CS_DIR/libpionrt_simd.a" ] || [ -e "$_CS_DIR/pion_simd.o" ]; then
    echo "FAIL: build-runtime.sh --rt-lib/--cli-lib wrote an unrequested libpionrt_simd.a or pion_simd.o" >&2
    exit 1
fi
_CS_RT="$(ar t "$_CS_DIR/libpionrt.a" | grep -v '^__\.SYMDEF' | tr '\n' ' ')"
if [ "$_CS_RT" != "pion_rt.o pion_io.o pion_math.o pion_budget_stub.o " ]; then
    echo "FAIL: libpionrt.a members are '$_CS_RT', want 'pion_rt.o pion_io.o pion_math.o pion_budget_stub.o '" >&2
    exit 1
fi
cmp "$_CS_DIR/libpionrt.a" "$OUT_DIR/libpionrt.a" || {
    echo "FAIL: libpionrt.a of a --cli build differs from step 1's" >&2
    exit 1
}
for _CS_LIB in "$_CS_DIR/libpionrt_cli.a" "$OUT_DIR/libpionrt_cli.a"; do
    if ! ar t "$_CS_LIB" | grep -qx 'pion_simd_bytes.o'; then
        echo "FAIL: $_CS_LIB lacks the pion_simd_bytes.o member" >&2
        exit 1
    fi
done
cat > "$_CS_DIR/cli_simd_link.c" <<'CEOF'
#include "pion_rt.h"
#include <stdio.h>
int main(void) {
    void *hay = pion_str_from_cstr("abc needle xyz needle", 21);
    void *needle = pion_str_from_cstr("needle", 6);
    void *absent = pion_str_from_cstr("pion", 4);
    int32_t a = pion_simd_find_str(hay, 0, 21, needle);
    int32_t b = pion_simd_find_str(hay, 5, 21, needle);
    int32_t c = pion_simd_find_str(hay, 0, 21, absent);
    if (a != 4 || b != 15 || c != -1) {
        fprintf(stderr, "FAIL: pion_simd_find_str via libpionrt_cli.a: %d %d %d, want 4 15 -1\n", a, b, c);
        return 1;
    }
    return 0;
}
CEOF
"$CC" -std=c11 -O2 -Wall -Wextra -Werror ${DARWIN_MIN_FLAG:+$DARWIN_MIN_FLAG} -I"$RT_DIR" \
    "$_CS_DIR/cli_simd_link.c" "$OUT_DIR/libpionrt_cli.a" -lm -lpthread -o "$OUT_DIR/test_cli_simd_link"
}

check_single_obj_budget() {
_SO_DIR="$PREP_DIR/single_obj_budget"
mkdir -p "$_SO_DIR"
cat > "$_SO_DIR/test_budget_stub.c" <<'CEOF'
#include "pion_rt.h"
#include <stdint.h>
#include <stdio.h>
int main(void) {
    if (pion_rt_budget_counters(NULL, 8) != 0) return 1;
    int64_t buf[8];
    for (int i = 0; i < 8; i++) buf[i] = 0x55aa0000LL + i;
    if (pion_rt_budget_counters(buf, 0) != 0) return 2;
    if (pion_rt_budget_counters(buf, -1) != 0) return 3;
    for (int i = 0; i < 8; i++) {
        if (buf[i] != 0x55aa0000LL + i) return 4;
    }
    if (pion_rt_budget_counters(buf, 3) != 0) return 5;
    for (int i = 0; i < 3; i++) {
        if (buf[i] != 0) return 6;
    }
    for (int i = 3; i < 8; i++) {
        if (buf[i] != 0x55aa0000LL + i) return 7;
    }
    if (pion_rt_budget_counters(buf, 8) != 0) return 8;
    for (int i = 0; i < 8; i++) {
        if (buf[i] != 0) return 9;
    }
    return 0;
}
CEOF
"$CC" -std=c11 -O2 -ffp-contract=off -Wall -Wextra -Werror ${DARWIN_MIN_FLAG:+$DARWIN_MIN_FLAG} \
    -DPION_RT_WITH_MATH -DPION_RT_WITH_BUDGET_STUB \
    -I"$RT_DIR" -c "$RT_DIR/pion_rt.c" -o "$_SO_DIR/pion_rt_single.o"
"$CC" -std=c11 -O2 -Wall -Wextra -Werror ${DARWIN_MIN_FLAG:+$DARWIN_MIN_FLAG} \
    -I"$RT_DIR" "$_SO_DIR/test_budget_stub.c" "$_SO_DIR/pion_rt_single.o" -lm -lpthread \
    -o "$OUT_DIR/test_single_obj_budget"
}

check_hello_no_io() {
_HN_DIR="$PREP_DIR/hello_no_io"
mkdir -p "$_HN_DIR"
cat > "$_HN_DIR/hello_no_io.c" <<'CEOF'
#include "pion_rt.h"
int main(int argc, char **argv) {
    void *w = pion_world_init(argc, argv);
    void *s = pion_str_from_cstr("hello", 5);
    pion_world_println(w, s);
    pion_rc_dec(s);
    pion_rc_dec(w);
    return 0;
}
CEOF
_HN_GC="-Wl,--gc-sections"
if [ "$HOST_OS" = "Darwin" ]; then
    _HN_GC="-Wl,-dead_strip"
fi
"$CC" -std=c11 -O2 -ffunction-sections -Wall -Wextra -Werror ${DARWIN_MIN_FLAG:+$DARWIN_MIN_FLAG} \
    -I"$RT_DIR" "$_HN_DIR/hello_no_io.c" "$OUT_DIR/libpionrt.a" "$_HN_GC" -lm -lpthread -o "$OUT_DIR/test_hello_no_io"
if nm "$OUT_DIR/test_hello_no_io" | grep -Eq '(^|[[:space:]_])pion_(world_fs_read|fs_cpath)$'; then
    echo "FAIL: minimal hello program pulled pion_io.o symbols into test_hello_no_io" >&2
    exit 1
fi
_HN_OUT="$("$OUT_DIR/test_hello_no_io")"
if [ "$_HN_OUT" != "hello" ]; then
    echo "FAIL: test_hello_no_io output '$_HN_OUT', want 'hello'" >&2
    exit 1
fi
}

# Each job owns its outputs and log. Keep errexit active in multi-command
# jobs and drain even on interruption before removing their private tree.
prep_start() {
    name=$1
    shift
    "$@" >"$PREP_DIR/$name.log" 2>&1 &
    PREP_JOBS="$PREP_JOBS $!:$name"
}

build_tests() {
PREP_DIR=$(mktemp -d "$OUT_DIR/rt-prep.XXXXXX")
trap 'trap "" INT TERM HUP; wait || true; rm -rf "$PREP_DIR"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
PREP_JOBS=""
if [ "$MODE" = prep ]; then
    prep_start qbe sh "$ROOT_DIR/scripts/build-qbe.sh" "$OUT_DIR/qbe"
fi
prep_start glob check_glob
prep_start cli_simd check_cli_simd
prep_start single_obj_budget check_single_obj_budget
prep_start hello_no_io check_hello_no_io
prep_start archive build_hooks_archive
if [ "$HOST_OS" = Darwin ]; then
    prep_start darwin check_darwin
fi
prep_start rt "$CC" -std=c11 -O2 -Wall -Wextra -Werror ${DARWIN_MIN_FLAG:+$DARWIN_MIN_FLAG} -I"$RT_DIR" \
    "$RT_DIR/test_rt.c" "$OUT_DIR/pion_cli.o" "$OUT_DIR/libpionrt.a" -lm -lpthread -o "$OUT_DIR/test_rt_o2"
if [ "$HOST_OS" = "Linux" ]; then
    case "$HOST_ARCH" in
        x86_64|amd64|aarch64|arm64)
            prep_start tpc "$CC" -std=c11 -O2 -DPION_TP_CACHE=1 -DPION_TEST_SCOPE_REAP_HOOK -Wall -Wextra -Werror -I"$RT_DIR" \
                "$RT_DIR/pion_rt.c" "$RT_DIR/pion_math.c" "$RT_DIR/pion_budget_stub.c" "$OUT_DIR/pion_cli.o" "$RT_DIR/test_rt.c" -lm -lpthread -o "$OUT_DIR/test_rt_tpc_o2"
            ;;
    esac
fi
prep_start reap "$CC" -std=c11 -O2 -DPION_TEST_SCOPE_REAP_HOOK -DPION_CHAN_TEST_GAPS -Wall -Wextra -Werror -I"$RT_DIR" \
    "$RT_DIR/pion_rt.c" "$RT_DIR/pion_math.c" "$RT_DIR/pion_budget_stub.c" "$OUT_DIR/pion_cli.o" "$RT_DIR/test_rt.c" "$RT_DIR/test_chan.c" -lm -lpthread -o "$OUT_DIR/test_rt_reap"
prep_start hooks "$CC" -std=c11 -O2 -Wall -Wextra -Werror -I"$RT_DIR" \
    '-DPION_RT_ALLOC_HEADER="test_alloc_hooks.h"' \
    -DPION_RT_MALLOC=pion_test_hook_malloc \
    -DPION_RT_CALLOC=pion_test_hook_calloc \
    -DPION_RT_REALLOC=pion_test_hook_realloc \
    -DPION_RT_FREE=pion_test_hook_free \
    "$RT_DIR/pion_rt.c" "$RT_DIR/test_alloc_hooks.c" -lm -lpthread -o "$OUT_DIR/test_alloc_hooks"
prep_start adjacent "$CC" -std=c11 -O2 -Wall -Wextra -Werror -I"$RT_DIR" -DPION_TEST_NO_SLAB \
    '-DPION_RT_ALLOC_HEADER="test_alloc_hooks.h"' \
    -DPION_RT_MALLOC=pion_test_hook_malloc \
    -DPION_RT_CALLOC=pion_test_hook_calloc \
    -DPION_RT_REALLOC=pion_test_hook_realloc \
    -DPION_RT_FREE=pion_test_hook_free \
    "$RT_DIR/pion_rt.c" "$RT_DIR/test_bytes_adjacent.c" -lm -lpthread -o "$OUT_DIR/test_bytes_adjacent"
prep_start simd "$CC" -std=c11 -O2 -ffp-contract=off -Wall -Wextra -Werror ${DARWIN_MIN_FLAG:+$DARWIN_MIN_FLAG} -I"$RT_DIR" \
    "$RT_DIR/test_simd.c" "$OUT_DIR/libpionrt_simd.a" -o "$OUT_DIR/test_simd_o2"

failed=0
for job in $PREP_JOBS; do
    name=${job#*:}
    if ! wait "${job%%:*}"; then
        echo "FAIL: runtime preparation ($name)" >&2
        failed=1
    fi
    cat "$PREP_DIR/$name.log"
done
rm -rf "$PREP_DIR"
trap - EXIT INT TERM HUP
if [ "$failed" -eq 0 ] && [ "$MODE" = prep ]; then
    need_built build-qbe.sh "$OUT_DIR/qbe"
fi
return "$failed"
}

step_prep() {
echo "=== 1. Build libpionrt.a / libpionrt_cli.a ==="
CC="$CC" sh "$ROOT_DIR/scripts/build-runtime.sh" --out-dir "$OUT_DIR" --cli
need_built build-runtime.sh "$OUT_DIR/libpionrt.a" "$OUT_DIR/libpionrt_cli.a" \
    "$OUT_DIR/libpionrt_simd.a" "$OUT_DIR/pion_rt.o" "$OUT_DIR/pion_io.o" "$OUT_DIR/pion_cli.o"
_EXTRA_HOOK_FLAGS='-DPION_RT_ALLOC_HEADER="test_alloc_hooks.h" -DPION_RT_MALLOC=pion_test_hook_malloc -DPION_RT_CALLOC=pion_test_hook_calloc -DPION_RT_REALLOC=pion_test_hook_realloc -DPION_RT_FREE=pion_test_hook_free'
# No compiler may compete with the benchmark or the functional tests.
build_tests

echo "=== 2. Run unit + MT + 4-core speedup benchmark (-O2) ==="
# test_rt links pion_cli.o, whose constructor opts the process into THP as it
# does pionc: the functional runs take the user-program default
# (PION_NO_THP=1); the --slab-thp runs below cover both THP states.
if [ "${PION_SKIP_BENCH:-0}" = "1" ]; then
    echo "runtime bench skipped (PION_SKIP_BENCH=1)"
    PION_NO_THP=1 "$OUT_DIR/test_rt_o2"
else
    PION_NO_THP=1 "$OUT_DIR/test_rt_o2" --bench
fi
# spawn workers keep their explicit 8 MiB stacks under a 1 MiB RLIMIT_STACK.
(ulimit -s 1024 && PION_NO_THP=1 "$OUT_DIR/test_rt_o2" --spawn-stack)
# #thread_local: a foreign thread in a fresh ST process forces MT without
# stealing tid 1, and a recursive initializer traps with its diagnostic.
"$OUT_DIR/test_rt_o2" --tl-st-foreign
"$OUT_DIR/test_rt_o2" --tl-st-enter
"$OUT_DIR/test_rt_o2" --mt-switch
"$OUT_DIR/test_rt_o2" --tl-owner-exit
"$OUT_DIR/test_rt_o2" --tl-mt-first-exit
"$OUT_DIR/test_rt_o2" --tl-seq-handoff
"$OUT_DIR/test_rt_o2" --tp-cache
"$OUT_DIR/test_rt_o2" --immortal-ascii-mt
PION_NO_THP=1 "$OUT_DIR/test_rt_o2" --slab-subpage
if [ "$HOST_OS" = "Linux" ]; then
    # test_rt links pion_cli.o, whose constructor opts into THP like pionc:
    # cover the user-program default (no THP) and the advised mappings.
    PION_NO_THP=0 "$OUT_DIR/test_rt_o2" --slab-thp
    PION_NO_THP=1 "$OUT_DIR/test_rt_o2" --slab-thp
    PION_NO_THP=1 "$OUT_DIR/test_rt_o2" --slab-thp-rlimit
fi
if [ "$HOST_OS" = "Linux" ]; then
    case "$HOST_ARCH" in
        x86_64|amd64|aarch64|arm64)
            "$OUT_DIR/test_rt_tpc_o2" --tp-cache
            "$OUT_DIR/test_rt_tpc_o2" --tl-st-foreign
            "$OUT_DIR/test_rt_tpc_o2" --tl-st-enter
            "$OUT_DIR/test_rt_tpc_o2" --mt-switch
            "$OUT_DIR/test_rt_tpc_o2" --tl-owner-exit
            "$OUT_DIR/test_rt_tpc_o2" --tl-mt-first-exit
            "$OUT_DIR/test_rt_tpc_o2" --tl-seq-handoff
            ;;
    esac
fi
if "$OUT_DIR/test_rt_o2" --tl-reentry 2>"$OUT_DIR/tl_reentry.err" || ! grep -q '#thread_local reentry' "$OUT_DIR/tl_reentry.err"; then
    echo "FAIL: recursive #thread_local init did not trap" >&2
    exit 1
fi
# pion_str_concat_mix rejects a part count outside 0..64 with the length error.
for f in --mix-over64 --mix-neg; do
    if "$OUT_DIR/test_rt_o2" $f 2>"$OUT_DIR/mix_n.err" || ! grep -q 'container length exceeds maximum' "$OUT_DIR/mix_n.err"; then
        echo "FAIL: pion_str_concat_mix $f was not rejected" >&2
        exit 1
    fi
done
# Deterministic scope auto-reap gate (test-only hook; zero cost in production libpionrt.a).
PION_NO_THP=1 "$OUT_DIR/test_rt_reap" --scope-reap
PION_NO_THP=1 "$OUT_DIR/test_rt_reap" --chan-gaps
PION_NO_THP=1 "$OUT_DIR/test_rt_reap" --slab-subpage
PION_NO_THP=1 "$OUT_DIR/test_rt_reap" --slab-short-lived
# Optional PION_RT_{MALLOC,CALLOC,REALLOC,FREE} custom allocator override + FFI boundary gate.
"$OUT_DIR/test_alloc_hooks"
# take_imm tells inline Bytes from a separate buffer by drop_fn, not address:
# no slab + gap-free bump hooks put the buffer right after its PionBytes.
"$OUT_DIR/test_bytes_adjacent"
# Verify single-entrypoint `build-runtime.sh` PION_RT_EXTRA_CFLAGS pass-through.
_PF_EXTRA="$(CC="$CC" PION_RT_EXTRA_CFLAGS="$_EXTRA_HOOK_FLAGS" sh "$ROOT_DIR/scripts/build-runtime.sh" --print-flags)"
case "$_PF_EXTRA" in
    *"-ffp-contract=off"*) ;;
    *)
        echo "FAIL: build-runtime.sh --print-flags missing -ffp-contract=off: $_PF_EXTRA" >&2
        exit 1
        ;;
esac
case "$_PF_EXTRA" in
    *"-DPION_RT_MALLOC=pion_test_hook_malloc"*) ;;
    *)
        echo "FAIL: build-runtime.sh --print-flags did not include PION_RT_EXTRA_CFLAGS" >&2
        exit 1
        ;;
esac
if [ "$HOST_QBE_TGT" = arm64_apple ] && command -v otool >/dev/null 2>&1; then
    for _OBJ in "$OUT_DIR/pion_rt.o" "$OUT_DIR/pion_io.o" "$OUT_DIR/libpionrt_simd.a"; do
        if [ -f "$_OBJ" ] && otool -tV "$_OBJ" | grep -Eq '[[:space:]](fmadd|fmsub|fnmadd|fnmsub|fmla|fmls)([.[:space:]]|$)'; then
            echo "FAIL: Darwin arm64 $_OBJ contains FMA instructions" >&2
            exit 1
        fi
    done
fi
"$OUT_DIR/test_alloc_hooks_archive"
# On-demand Native SIMD RGBA8/P75-B/strip4 runtime parity + OOB/overlap gate.
"$OUT_DIR/test_simd_o2"
# pion_simd_find_str from libpionrt_cli.a alone, as `pionc` links it.
"$OUT_DIR/test_cli_simd_link"
# Single-object runtime build (`-DPION_RT_WITH_MATH -DPION_RT_WITH_BUDGET_STUB`,
# matching the Windows MSVC path) exports pion_rt_budget_counters returning 0.
"$OUT_DIR/test_single_obj_budget"
if "$CC" -std=c11 -fsyntax-only -I"$RT_DIR" -DPION_RT_MALLOC=malloc "$RT_DIR/pion_rt.c" 2>/dev/null; then
    echo "FAIL: partial PION_RT_MALLOC override compiled without error" >&2
    exit 1
fi
}

# One process per CPU, at most 4, and 2 GiB of memory for each.
tsan_at_once() {
    if [ "$HOST_OS" = "Darwin" ]; then
        _cpus=$(sysctl -n hw.ncpu)
        _gib=$(( $(sysctl -n hw.memsize) / 1073741824 ))
    else
        _cpus=$(getconf _NPROCESSORS_ONLN)
        _gib=$(( $(awk '/^MemTotal:/ { print $2 }' /proc/meminfo) / 1048576 ))
    fi
    _n=$_cpus
    [ "$_n" -le $((_gib / 2)) ] || _n=$((_gib / 2))
    [ "$_n" -le 4 ] || _n=4
    [ "$_n" -ge 1 ] || _n=1
    echo "$_n"
}

# tsan_start <binary> "<PION_NO_THP or -> <flags>"...: run every item in <binary>,
# at most tsan_at_once together. Item N logs to $TSAN_LOGS/N; N.rc appears when it ends.
tsan_start() {
    _bin=$1
    shift
    _lanes=$(tsan_at_once)
    rm -rf "$TSAN_LOGS"
    mkdir -p "$TSAN_LOGS"
    _i=0
    for _item in "$@"; do
        _i=$((_i + 1))
        printf '%s\n' "$_item" > "$TSAN_LOGS/$_i.item"
    done
    _lane=0
    TSAN_LANES=""
    while [ "$_lane" -lt "$_lanes" ]; do
        _lane=$((_lane + 1))
        tsan_lane "$_bin" "$_i" &
        TSAN_LANES="$TSAN_LANES $!"
    done
}

# Take the next free item (mkdir claims it) until none is left.
tsan_lane() {
    _k=0
    while [ "$_k" -lt "$2" ]; do
        _k=$((_k + 1))
        mkdir "$TSAN_LOGS/$_k.claim" 2>/dev/null || continue
        read -r _thp _flags < "$TSAN_LOGS/$_k.item"
        _rc=0
        if [ "$_thp" = - ]; then
            "$1" ${_flags:+"$_flags"} > "$TSAN_LOGS/$_k" 2>&1 || _rc=$?
        else
            PION_NO_THP=$_thp "$1" ${_flags:+"$_flags"} > "$TSAN_LOGS/$_k" 2>&1 || _rc=$?
        fi
        echo "$_rc" > "$TSAN_LOGS/$_k.rc"
    done
}

# tsan_finish <count>: print every log in order; fail unless <count> items ran and passed.
tsan_finish() {
    for _p in $TSAN_LANES; do wait "$_p" || true; done
    _k=0
    _passed=0
    _bad=0
    while [ -f "$TSAN_LOGS/$((_k + 1)).item" ]; do
        _k=$((_k + 1))
        [ ! -f "$TSAN_LOGS/$_k" ] || cat "$TSAN_LOGS/$_k"
        _rc=$(cat "$TSAN_LOGS/$_k.rc" 2>/dev/null || echo "none: it did not finish")
        if [ "$_rc" = 0 ]; then
            _passed=$((_passed + 1))
        else
            read -r _thp _flags < "$TSAN_LOGS/$_k.item"
            echo "FAIL: TSan test_rt ${_flags:-(full run)} (PION_NO_THP=$_thp), exit $_rc; its output is above" >&2
            _bad=1
        fi
    done
    if [ "$_bad" -ne 0 ] || [ "$_passed" -ne "$1" ]; then
        echo "FAIL: TSan test_rt: $_passed items passed, want $1" >&2
        exit 1
    fi
    echo "[PASS] TSan test_rt: $_passed of $1 items"
}

step_tsan() {
TSAN_LOGS="$OUT_DIR/tsan-logs"
echo "=== 3. Run ThreadSanitizer (-fsanitize=thread) ==="
"$CC" -std=c11 -O1 -ffp-contract=off -g -fsanitize=thread -DPION_TEST_SCOPE_REAP_HOOK -DPION_TEST_IMMORTAL_ASCII_HOOK -Wall -Wextra -Werror -I"$RT_DIR" \
    "$RT_DIR/pion_rt.c" "$RT_DIR/pion_math.c" "$RT_DIR/pion_budget_stub.c" "$RT_DIR/pion_cli.c" "$RT_DIR/test_rt.c" -lm -lpthread -o "$OUT_DIR/test_rt_tsan"
# The full run and the items below are separate processes and one core each: run
# them together, or this chain alone decides when the macOS gate ends.
tsan_start "$OUT_DIR/test_rt_tsan" "1 " \
    "- --tl-st-foreign" "- --tl-st-enter" "- --mt-switch" "- --tl-owner-exit" "- --tl-mt-first-exit" \
    "- --tl-seq-handoff" "- --tp-cache" "- --immortal-ascii-mt" "- --immortal-ascii-state1-fallback" \
    "1 --scope-reap" "1 --slab-subpage" "0 --slab-thp" "1 --slab-thp"
tsan_finish 14
_want_children=45
case "$HOST_OS:$HOST_ARCH" in
    Darwin:arm64|Darwin:aarch64|Linux:x86_64|Linux:amd64) _want_children=49 ;;
esac
grep -qF "[PASS] child checks: ${_want_children} of ${_want_children} " "$TSAN_LOGS/1" ||
    { echo "FAIL: TSan test_rt did not report its ${_want_children} child checks" >&2; exit 1; }
if [ "$HOST_OS" = "Linux" ]; then
    case "$HOST_ARCH" in
        x86_64|amd64|aarch64|arm64)
            "$CC" -std=c11 -O1 -ffp-contract=off -g -fsanitize=thread -DPION_TP_CACHE=1 -DPION_TEST_SCOPE_REAP_HOOK -Wall -Wextra -Werror -I"$RT_DIR" \
                "$RT_DIR/pion_rt.c" "$RT_DIR/pion_math.c" "$RT_DIR/pion_budget_stub.c" "$RT_DIR/pion_cli.c" "$RT_DIR/test_rt.c" -lm -lpthread -o "$OUT_DIR/test_rt_tpc_tsan"
            tsan_start "$OUT_DIR/test_rt_tpc_tsan" "- --tp-cache" "- --tl-st-foreign" "- --tl-st-enter" \
                "- --mt-switch" "- --tl-owner-exit" "- --tl-mt-first-exit" "- --tl-seq-handoff"
            tsan_finish 7
            ;;
    esac
fi
rm -rf "$TSAN_LOGS"
}

step_asan() {
echo "=== 4. Run AddressSanitizer (-fsanitize=address) ==="
"$CC" -std=c11 -O1 -ffp-contract=off -g -fsanitize=address -DPION_TEST_SCOPE_REAP_HOOK -DPION_TEST_IMMORTAL_ASCII_HOOK -Wall -Wextra -Werror -I"$RT_DIR" \
    "$RT_DIR/pion_rt.c" "$RT_DIR/pion_math.c" "$RT_DIR/pion_budget_stub.c" "$RT_DIR/pion_cli.c" "$RT_DIR/test_rt.c" -lm -lpthread -o "$OUT_DIR/test_rt_asan"
PION_NO_THP=1 "$OUT_DIR/test_rt_asan"
"$OUT_DIR/test_rt_asan" --tl-st-foreign
"$OUT_DIR/test_rt_asan" --tl-st-enter
"$OUT_DIR/test_rt_asan" --mt-switch
"$OUT_DIR/test_rt_asan" --tl-owner-exit
"$OUT_DIR/test_rt_asan" --tl-mt-first-exit
"$OUT_DIR/test_rt_asan" --tl-seq-handoff
"$OUT_DIR/test_rt_asan" --tp-cache
"$OUT_DIR/test_rt_asan" --immortal-ascii-mt
"$OUT_DIR/test_rt_asan" --immortal-ascii-state1-fallback
PION_NO_THP=0 "$OUT_DIR/test_rt_asan" --slab-thp
if [ "$HOST_OS" = "Linux" ]; then
    case "$HOST_ARCH" in
        x86_64|amd64|aarch64|arm64)
            "$CC" -std=c11 -O1 -ffp-contract=off -g -fsanitize=address -DPION_TP_CACHE=1 -DPION_TEST_SCOPE_REAP_HOOK -Wall -Wextra -Werror -I"$RT_DIR" \
                "$RT_DIR/pion_rt.c" "$RT_DIR/pion_math.c" "$RT_DIR/pion_budget_stub.c" "$RT_DIR/pion_cli.c" "$RT_DIR/test_rt.c" -lm -lpthread -o "$OUT_DIR/test_rt_tpc_asan"
            "$OUT_DIR/test_rt_tpc_asan" --tp-cache
            "$OUT_DIR/test_rt_tpc_asan" --tl-st-foreign
            "$OUT_DIR/test_rt_tpc_asan" --tl-st-enter
            "$OUT_DIR/test_rt_tpc_asan" --mt-switch
            "$OUT_DIR/test_rt_tpc_asan" --tl-owner-exit
            "$OUT_DIR/test_rt_tpc_asan" --tl-mt-first-exit
            "$OUT_DIR/test_rt_tpc_asan" --tl-seq-handoff
            ;;
    esac
fi
"$CC" -std=c11 -O1 -ffp-contract=off -g -fsanitize=address,undefined -fno-sanitize-recover=all -Wall -Wextra -Werror -I"$RT_DIR" \
    "$RT_DIR/pion_simd.c" "$RT_DIR/pion_simd_strip.c" "$RT_DIR/pion_simd_f32.c" "$RT_DIR/pion_simd_bytes.c" "$RT_DIR/pion_simd_crc32.c" "$RT_DIR/pion_simd_crc32c.c" "$RT_DIR/pion_simd_blake3.c" "$RT_DIR/pion_simd_teddy.c" "$RT_DIR/pion_simd_csv.c" "$RT_DIR/test_simd.c" -o "$OUT_DIR/test_simd_asan"
"$OUT_DIR/test_simd_asan"
}

check_sqrt() {
    if [ "$1" = "$HOST_QBE_TGT" ]; then
        asm="$OUT_DIR/smoke_qbe.s"
    else
        asm="$OUT_DIR/smoke_qbe_$1.s"
        "$OUT_DIR/qbe" -t "$1" -o "$asm" "$OUT_DIR/smoke_qbe.ssa"
    fi
    echo "Checking $1 assembly for $2"
    grep -nF "$2" "$asm" || {
        echo "FAIL: expected hardware $2 in $1 assembly" >&2
        exit 1
    }
}

step_smoke() {
if [ "$HOST_OS" = "Darwin" ]; then
    CC="$CC" sh "$ROOT_DIR/scripts/test-no-crash-report.sh"
fi
echo "=== 5. QBE $HOST_QBE_TGT End-to-End ABI Smoke Test ==="
if [ ! -x "$OUT_DIR/qbe" ]; then
    sh "$ROOT_DIR/scripts/build-qbe.sh" "$OUT_DIR/qbe"
    need_built build-qbe.sh "$OUT_DIR/qbe"
fi

cat > "$OUT_DIR/smoke_qbe.ssa" <<'EOF'
data $hello = { b "hello from qbe+pionrt", b 0 }

function $worker(l %env) {
@start
    %old =l call $pion_atomic_fetch_add(l %env, l 10)
    ret
}

export function w $main(w %argc, l %argv) {
@start
    %w =l call $pion_world_init(w %argc, l %argv)
    %s =l call $pion_str_from_cstr(l $hello, l 21)
    call $pion_world_println(l %w, l %s)

    %atom =l call $pion_atomic_new(l 2)
    %sc =l call $pion_scope_begin()
    call $pion_scope_spawn(l %sc, l $worker, l %atom)
    call $pion_scope_spawn(l %sc, l $worker, l %atom)
    call $pion_scope_spawn(l %sc, l $worker, l %atom)
    call $pion_scope_spawn(l %sc, l $worker, l %atom)
    call $pion_scope_end(l %sc)

    %val =l call $pion_atomic_load(l %atom)
    %num =l call $pion_int_to_str(l %val)
    call $pion_world_println(l %w, l %num)

    %sq =d sqrt d_1764.0
    %sqi =l dtosi %sq
    %sqstr =l call $pion_int_to_str(l %sqi)
    call $pion_world_println(l %w, l %sqstr)

    call $pion_rc_dec(l %sqstr)
    call $pion_rc_dec(l %num)
    call $pion_rc_dec(l %atom)
    call $pion_rc_dec(l %s)
    call $pion_rc_dec(l %w)
    ret 0
}
EOF

T0="$(python3 -S -c 'import time; print(int(time.time()*1000))')"
"$OUT_DIR/qbe" -t "$HOST_QBE_TGT" -o "$OUT_DIR/smoke_qbe.s" "$OUT_DIR/smoke_qbe.ssa"
# Through the compiler driver: the /usr/bin/as shim may spend seconds (4 s on CI
# runners, 27 s seen locally) looking the same assembler up with xcrun.
"$CC" ${DARWIN_MIN_FLAG:+$DARWIN_MIN_FLAG} -c "$OUT_DIR/smoke_qbe.s" -o "$OUT_DIR/smoke_qbe.o"
"$CC" ${DARWIN_MIN_FLAG:+$DARWIN_MIN_FLAG} "$OUT_DIR/smoke_qbe.o" "$OUT_DIR/libpionrt.a" -lm -lpthread -o "$OUT_DIR/smoke_qbe"
T1="$(python3 -S -c 'import time; print(int(time.time()*1000))')"

SMOKE_SIZE="$(wc -c < "$OUT_DIR/smoke_qbe" | tr -d ' ')"
SMOKE_OUT="$("$OUT_DIR/smoke_qbe")"
echo "QBE smoke compile time: $((T1 - T0)) ms, binary size: $SMOKE_SIZE bytes"
echo "QBE smoke output:"
echo "$SMOKE_OUT"

EXPECTED_OUT="$(printf 'hello from qbe+pionrt\n42\n42')"
if [ "$SMOKE_OUT" != "$EXPECTED_OUT" ]; then
    echo "FAIL: QBE smoke output mismatch! Expected:" >&2
    echo "$EXPECTED_OUT" >&2
    exit 1
fi

echo "Checking QBE hardware sqrt emission:"
check_sqrt arm64_apple fsqrt
check_sqrt amd64_sysv sqrtsd
check_sqrt rv64 fsqrt.d
check_sqrt arm64 fsqrt
if [ "$HOST_QBE_TGT" = arm64_apple ] && command -v otool >/dev/null 2>&1; then
    otool -tV "$OUT_DIR/smoke_qbe" | grep 'fsqrt' || {
        echo "FAIL: expected hardware fsqrt in otool disassembly" >&2
        exit 1
    }
fi
echo "[PASS] QBE $HOST_QBE_TGT end-to-end ABI & cross-target hardware sqrt smoke test"
}

if [ "$MODE" = "prep" ]; then
    step_prep
    exit 0
elif [ "$MODE" = "step" ]; then
    case "$STEP_NAME" in
        tsan)  step_tsan ;;
        asan)  step_asan ;;
        smoke) step_smoke ;;
        *) echo "FAIL: unknown test-runtime.sh --step '$STEP_NAME'" >&2; exit 2 ;;
    esac
    exit 0
fi

step_prep

# Steps 3-5 are independent (own binaries and outputs): run them concurrently,
# after the 4-core speedup benchmark above, and print their logs in order.
LOG_DIR="$(mktemp -d)"
TSAN_PID=""
ASAN_PID=""
SMOKE_PID=""
cleanup() {
    for P in $TSAN_PID $ASAN_PID $SMOKE_PID; do
        kill "$P" 2>/dev/null || true
        wait "$P" 2>/dev/null || true
    done
    rm -rf "$LOG_DIR"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# `set -e` stays in force inside each background subshell (unlike in `step || ...`).
(step_tsan) > "$LOG_DIR/tsan.log" 2>&1 &
TSAN_PID=$!
(step_asan) > "$LOG_DIR/asan.log" 2>&1 &
ASAN_PID=$!
(step_smoke) > "$LOG_DIR/smoke.log" 2>&1 &
SMOKE_PID=$!

STEP_RC=0
wait "$TSAN_PID" || { STEP_RC=1; echo "FAIL: runtime ThreadSanitizer step" >&2; }
TSAN_PID=""
wait "$ASAN_PID" || { STEP_RC=1; echo "FAIL: runtime AddressSanitizer step" >&2; }
ASAN_PID=""
wait "$SMOKE_PID" || { STEP_RC=1; echo "FAIL: QBE smoke step" >&2; }
SMOKE_PID=""
cat "$LOG_DIR/tsan.log" "$LOG_DIR/asan.log" "$LOG_DIR/smoke.log"
exit "$STEP_RC"
