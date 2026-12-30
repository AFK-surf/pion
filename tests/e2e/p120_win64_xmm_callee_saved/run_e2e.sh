#!/bin/sh
# P120: Microsoft x64 frames in QBE `amd64_win`
# (Lean: tests/lean/proofs/QbeWin64XmmCalleeSaved.lean).
#   amd64/winabi.c / targ.c   only xmm0..xmm5 are caller-saved
#             (`amd64_winabi_rsave`), values live across calls may stay in
#             xmm6..xmm14; vastart addresses the caller's home slot; call
#             return / argument register counts fixed;
#   amd64/emit.c   `winabi_prologue`: pushes, one `subq` (pages probed below
#             %rsp first), `leaq 112(%rsp), %rbp` in frames that use %rbp, 128-bit `movups`
#             saves of the used xmm6..xmm14 and the emitter's xmm15 scratch
#             (`winabi_uses_xmm15`), all described by `.seh_*` directives
#             (.pdata / .xdata); %rsp 16-byte aligned after every prologue;
#             epilogues restore from the frame base, `leaq fsz-112(%rbp), %rsp` /
#             `addq`, pops;
#   {amd64,arm64,rv64}/isel.c   fixed allocs laid out from largest alignment
#             down and the slot area padded to the max alloc alignment (an
#             alloc16 after an alloc4, or alloc8 after alloc4 in top-down
#             frames, used to land 4 bytes off).
# Verifies:
#   1. gen_il.py fixture.ssa, 25 Win64 functions: a leaf with > 18 live
#      doubles, stack arguments and an alloc16 slot; a non-leaf keeping 10
#      doubles across two calls; varargs; a dynamic alloca; 8 KB frames (leaf
#      and non-leaf, both on %rbp, probed); the three xmm15 scratch forms; a
#      function touching only xmm0..xmm5; mixed alloc4 / alloc8 / alloc16;
#      dynamic allocas behind 0..7 pushed GPRs; the call-site %rsp of callees
#      (p120_rsp). check_frames.py checks the prologue / epilogue shape, the
#      saved set (exactly the xmm6..xmm15 the body uses), disjoint 16-byte
#      aligned save cells clear of every frame access, alignment, matching
#      restores and pops; 12 mutants (dropped / moved / overlapping restore,
#      missing save, wrong addq / leaq, missing dynalloc reset, undescribed push,
#      misaligned frame, lying .seh_savexmm / .seh_setframe, the pre-fix output) are rejected.
#   2. Real execution on x86-64 hosts (Linux: the same text assembled as ELF,
#      to_elf.py only rewrites COFF section directives and drops .seh_*;
#      Windows: as is): harness.S fills all 10 of xmm6..xmm15 with distinct
#      128-bit patterns and rbx rbp rdi rsi r12..r15 with patterns, makes a
#      Win64 call (shadow space, stack arguments, aligned %rsp) and the C
#      driver checks the 160 bytes of xmm6..xmm15, the GPRs, %rsp and the
#      result (which folds alloc16 / dynamic-alloca addresses mod 16 and the
#      callee entry %rsp mod 16) bit for bit against gen_il.py's Python
#      reference, 3 seeds per case; restore and misalignment mutants fail.
#   2b. With PE/COFF binutils (MSYS2 on Windows, mingw-w64 elsewhere;
#      PION_REQUIRE_COFF=1 to insist): check_unwind.py decodes `objdump -x`
#      .pdata / .xdata of every framed function and matches the unwind codes
#      to the prologue instructions; a lying .seh_savexmm is caught.
#   3. nbody / spectralnorm / mandelbrot_mt --release SSA and the bootstrap
#      seed (the whole compiler): every amd64_win function passes
#      check_frames.py; amd64_sysv has no xmm saves.
#   4. An ASan + UBSan QBE replays every input above for amd64_win, amd64_sysv
#      (text and --obj), arm64 and arm64_apple with output equal to out/qbe.
#   5. rega_hint.ssa: cross-target (amd64_win, amd64_win --seh, amd64_sysv,
#      arm64_apple) regression check verifying zero `endbr64` on amd64_win and
#      no caller-saved/callee-saved ping-pong moves for call-crossing temps.
#   6. Automatic Windows ABI: each build below probes `$CC -dumpmachine`
#      once (single-file --emit-asm / --emit-obj, multi-file --emit-asm).
#      Explicit PION_WIN_ABI skips the probe. The answer stays process-local
#      (same `$CC` path and PION_CACHE_DIR switching msvc -> gnu -> msvc).
# Process creation is what costs on Windows (MSYS2): the checks that need no
# C compiler run in one Python process (`p120_batch.py static`, sections 1,
# 2b-direct, 2c's frames, 3, 4, 5), the checks of what cc / clang / lld-link
# produce in another at the end (`p120_batch.py verify`), and the shell reads
# program output with builtins instead of `$(...)` pipelines.
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$0" in */*) HERE=${0%/*} ;; *) HERE=. ;; esac
ROOT_DIR=$(CDPATH= cd -- "$HERE/../../.." && pwd)
DIR="$ROOT_DIR/tests/e2e/p120_win64_xmm_callee_saved"
QBE="${PION_QBE:-$ROOT_DIR/out/qbe}"
CC_BIN="${CC:-cc}"
command -v "$CC_BIN" >/dev/null 2>&1 || CC_BIN=gcc
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"
mkdir -p "$PION_CACHE_DIR"
fail() {
  echo "FAIL: p120 $*" >&2
  exit 1
}
[ -x "$QBE" ] || fail "QBE binary not found at $QBE"
HOST_SM=$(uname -sm)
HOST_S=${HOST_SM% *}
HOST_M=${HOST_SM##* }

# macOS ARM64 runs only what it alone can: the mixed alloc4 / alloc8 / alloc16
# frames of arm64_apple executed natively (text through the system assembler,
# and `--obj`). Everything else here reads QBE text or object output, which is
# the same on every host, and runs on Linux (x86-64 hosts also execute the
# Win64 frames). PION_P120_ALL=1 runs every section on macOS too; with
# PION_OFFLOAD_ONLY=1 (daily backstop) the native arm64_apple mix_alloc
# execution is skipped because the merge queue already ran it.
if [ "$HOST_S/$HOST_M" = "Darwin/arm64" ] && [ "${PION_P120_ALL:-0}" != 1 ] && [ "${PION_OFFLOAD_ONLY:-0}" != 1 ]; then
  "$QBE" -t arm64_apple -o "$TMP_DIR/mix_arm64_apple.s" "$DIR/mix_alloc.ssa"
  "$QBE" -t arm64_apple --obj -o "$TMP_DIR/mix_arm64.o" "$DIR/mix_alloc.ssa"
  "$CC_BIN" -std=c99 -O1 "$DIR/mix_drv.c" "$TMP_DIR/mix_arm64_apple.s" -o "$TMP_DIR/mix_txt"
  "$TMP_DIR/mix_txt" || fail "arm64_apple text mix_alloc alignment"
  "$CC_BIN" -std=c99 -O1 "$DIR/mix_drv.c" "$TMP_DIR/mix_arm64.o" -o "$TMP_DIR/mix_obj"
  "$TMP_DIR/mix_obj" || fail "arm64_apple --obj mix_alloc alignment"
  echo "p120 OK (macOS ARM64: native arm64_apple mixed-alloc frames, text and --obj; the host-independent sections run on Linux)"
  exit 0
fi

CR=$(printf '\r')
# Sets LAST to what `printf '%s\n' "$(cat FILE)" | tr -d '\r' | tail -n 1`
# prints: the last line once trailing newlines are dropped, without its CRs.
last_line() { # <file>
  LAST=
  while IFS= read -r _l || [ -n "$_l" ]; do
    [ -z "$_l" ] || LAST=$_l
  done < "$1"
  while :; do
    case $LAST in
      *"$CR"*) LAST=${LAST%%"$CR"*}${LAST#*"$CR"} ;;
      *) break ;;
    esac
  done
}

RUN=""
case "$HOST_S/$HOST_M" in
  Linux/x86_64|Linux/amd64) RUN=elf ;;
  MINGW*/x86_64|MSYS*/x86_64|CYGWIN*/x86_64) RUN=pe ;;
esac
# Discover Clang (for `--seh` associative COFF COMDAT assembly) and lld-link
# (for linked PE32+ `/OPT:REF` verification), including standard Windows LLVM
# install paths used alongside MSYS2 (matching p98_section_gc).
CLANG_BIN=""
printf '.section .text$p,"xr",one_only,p\n.globl p\np:\n\tret\n' > "$TMP_DIR/clang_probe.s"
for cand in clang "/c/Program Files/LLVM/bin/clang.exe"; do
  if command -v "$cand" >/dev/null 2>&1 || [ -x "$cand" ]; then
    if "$cand" --target=x86_64-pc-windows-msvc -c "$TMP_DIR/clang_probe.s" -o "$TMP_DIR/clang_probe.obj" 2>/dev/null; then
      CLANG_BIN="$cand"
      break
    fi
  fi
done
LLD_LINK=""
for cand in lld-link lld-link-21 lld-link-20 lld-link-19 lld-link-18 \
    /usr/lib/llvm-21/bin/lld-link /usr/lib/llvm-19/bin/lld-link /usr/lib/llvm-18/bin/lld-link \
    "/c/Program Files/LLVM/bin/lld-link.exe"; do
  if command -v "$cand" >/dev/null 2>&1 || [ -x "$cand" ]; then
    LLD_LINK="$cand"
    break
  fi
done
if command -v cygpath >/dev/null 2>&1; then
  TMP_NAT="$(cygpath -w "$TMP_DIR")"
  NAT_SEP='\'
else
  TMP_NAT="$TMP_DIR"
  NAT_SEP='/'
fi
DRV_SAN=""
printf 'int main(void){return 0;}\n' > "$TMP_DIR/ubsan_probe.c"
if "$CC_BIN" "$TMP_DIR/ubsan_probe.c" -fsanitize=undefined -fno-sanitize-recover=all \
  -o "$TMP_DIR/ubsan_probe" 2>/dev/null && "$TMP_DIR/ubsan_probe"; then
  DRV_SAN="-fsanitize=undefined -fno-sanitize-recover=all"
elif [ -n "$RUN" ] && [ "${PION_REQUIRE_SANITIZERS:-0}" = 1 ]; then
  fail "needs UBSan for the C driver (PION_REQUIRE_SANITIZERS=1) but $CC_BIN cannot build one"
fi
# Section 4's ASan + UBSan QBE.
SAN_QBE=""
if [ -n "${PION_QBE_SAN:-}" ] && [ -x "$PION_QBE_SAN" ]; then
  SAN_QBE="$PION_QBE_SAN"
else
  SAN_RC=0
  CC="$CC_BIN" sh "$ROOT_DIR/scripts/build-qbe-san.sh" "$TMP_DIR/sanq" || SAN_RC=$?
  if [ "$SAN_RC" -eq 0 ]; then
    SAN_QBE="$TMP_DIR/sanq/qbe"
  elif [ "$SAN_RC" -ne 77 ]; then
    fail "ASan+UBSan QBE build failed (exit $SAN_RC)"
  fi
fi
if [ -z "$SAN_QBE" ]; then
  if [ "${PION_REQUIRE_SANITIZERS:-0}" = 1 ]; then
    fail "needs ASan+UBSan (PION_REQUIRE_SANITIZERS=1) but $CC_BIN cannot build one"
  fi
  echo "NOTE: $CC_BIN -fsanitize=address,undefined unavailable; skipping the sanitized QBE replay"
fi
# Section 3: the 3 release benchmarks (`nbody`, `spectralnorm`,
# `mandelbrot_mt`) always run on every platform (producing the 3 `.ssa`
# inputs for section 4). Only the 54 MB `pionc-seed.ssa.gz` check (100%
# host-independent QBE text/assembly validation already covered on Linux
# x86_64 every PR and merge-queue run) is skipped, on Windows PE and where the
# caller sets P120_SKIP_SEED=1 (CI's Linux ARM64 E2E), unless PION_P120_ALL=1.
SKIP_SEED=0
if [ "${PION_P120_ALL:-0}" != 1 ] && { [ "$RUN" = pe ] || [ "${P120_SKIP_SEED:-0}" = 1 ]; }; then
  SKIP_SEED=1
  echo "NOTE: p120 section 3 (54 MB pionc-seed.ssa.gz) skipped on $HOST_S/$HOST_M (host-independent QBE checks covered by Linux x86_64; benchmarks still run; set PION_P120_ALL=1 to run all)"
fi

# 1., 2b-direct, 2c (frames, layout), 3., 4., 5.: one Python process; it also
# writes the fixture, the runtime mutants and (Linux) their ELF form.
python3 -SE "$DIR/p120_batch.py" static "$DIR" "$TMP_DIR" "$QBE" "$PIONC" "$ROOT_DIR" "$CLANG_BIN" "$SKIP_SEED" "$SAN_QBE" "$RUN"
F="$TMP_DIR/fix dir"
read -r NCALLS < "$TMP_DIR/ncalls"

# From here on the positional parameters collect the checks of
# `p120_batch.py verify` (run once, at the end) and DONE the lines it confirms.
set --
DONE=""
done_line() { DONE="$DONE$*
"; }
if [ -n "$CLANG_BIN" ]; then
  "$CLANG_BIN" -target x86_64-pc-windows-msvc -c "$TMP_DIR/winseh.s" -o "$TMP_DIR/winseh.obj" || fail "clang assemble winseh.s"
fi

# 2. Execute on x86-64 hosts; overlap section 6 (dumpmachine) with sections
# 2/2b/2c/5 on POSIX hosts where process spawning is cheap (same outputs and
# verify checks collected in order before p120_batch.py verify).
DM="$TMP_DIR/dumpmachine"
DM_NAT="${TMP_NAT}${NAT_SEP}dumpmachine"
DM_CAS="$TMP_DIR/dm_cas"
DM_CAS_NAT="${TMP_NAT}${NAT_SEP}dm_cas"
DM_CC=cc
case "$HOST_S" in MINGW*|MSYS*|CYGWIN*) DM_CC=cc.exe ;; esac
mkdir -p "$DM_CAS"
run_dumpmachine() {
  (
    unset PION_WIN_ABI
    "$CC_BIN" -std=c99 "$DIR/dm_cc.c" -o "$DM/$DM_CC"
    printf 'pub fn main(world : World) -> Int {\n  io_println(world, p120_dm_msg())\n  0\n}\n' > "$DM/pkg/main.pion"
    printf 'fn p120_dm_msg() -> String {\n  "dm"\n}\n' > "$DM/pkg/msg.pion"
    dm_run() { # <want calls> <triple> <label> <emit flag> <output name> <native input> [PION_WIN_ABI]
      want=$1 label=$3
      : > "$DM/calls"
      if [ -n "${7-}" ]; then
        PION_WIN_ABI=$7 CC="${DM_NAT}${NAT_SEP}$DM_CC" P120_DM_LOG="${DM_NAT}${NAT_SEP}calls" P120_DM_TRIPLE="$2" \
          PION_NO_DIRECT_OBJ=0 PION_CACHE_DIR="$DM_CAS_NAT" \
          "$PIONC" build --target amd64_win "$4" "${DM_NAT}${NAT_SEP}$5" "$6" > "$DM/out.log" 2>&1 \
          || { cat "$DM/out.log" >&2; fail "dumpmachine: $label build failed"; }
      else
        CC="${DM_NAT}${NAT_SEP}$DM_CC" P120_DM_LOG="${DM_NAT}${NAT_SEP}calls" P120_DM_TRIPLE="$2" \
          PION_NO_DIRECT_OBJ=0 PION_CACHE_DIR="$DM_CAS_NAT" \
          "$PIONC" build --target amd64_win "$4" "${DM_NAT}${NAT_SEP}$5" "$6" > "$DM/out.log" 2>&1 \
          || { cat "$DM/out.log" >&2; fail "dumpmachine: $label build failed"; }
      fi
      got=0
      while IFS= read -r _l; do got=$((got + 1)); done < "$DM/calls"
      [ "$got" -eq "$want" ] || fail "dumpmachine: $label ran -dumpmachine $got times, want $want"
    }
    dm_noseh() { [ -s "$1" ] || fail "dumpmachine: $2 missing assembly"; }
    msvc=x86_64-pc-windows-msvc
    gnu=x86_64-w64-windows-gnu
    single="${TMP_NAT}${NAT_SEP}seh_main.pion"
    pkg="${DM_NAT}${NAT_SEP}pkg"
    dm_run 1 "$msvc" "msvc --emit-asm" --emit-asm m1.s "$single"
    dm_run 1 "$msvc" "msvc --emit-obj" --emit-obj m1.o "$single"
    dm_run 1 "$msvc" "msvc multi-file --emit-asm" --emit-asm pkg.s "$pkg"
    dm_run 1 "$gnu" "gnu --emit-asm, same CC and CAS" --emit-asm g1.s "$single"
    dm_noseh "$DM/g1.s" "gnu --emit-asm"
    dm_run 1 "$gnu" "gnu --emit-obj, same CC and CAS" --emit-obj g1.o "$single"
    dm_run 1 "$gnu" "gnu multi-file --emit-asm" --emit-asm pkg_g.s "$pkg"
    dm_noseh "$DM/pkg_g.s" "gnu multi-file --emit-asm"
    dm_run 1 "$msvc" "msvc again, same CC and CAS" --emit-asm m2.s "$single"
    dm_run 0 "$gnu" "PION_WIN_ABI=msvc" --emit-asm e1.s "$pkg" msvc
    dm_run 0 "$msvc" "PION_WIN_ABI=mingw" --emit-asm e2.s "$pkg" mingw
    dm_noseh "$DM/e2.s" "PION_WIN_ABI=mingw"
  )
}
DM_PID=""
DM_RC=0
if [ "$RUN" != pe ]; then
  trap 'if [ -n "${DM_PID:-}" ]; then kill "$DM_PID" 2>/dev/null || true; wait "$DM_PID" 2>/dev/null || true; fi; rm -rf "$TMP_DIR"' EXIT
  run_dumpmachine > "$DM/lane.log" 2>&1 &
  DM_PID=$!
fi

if [ -n "$RUN" ]; then
  # shellcheck disable=SC2086
  "$CC_BIN" -std=c99 -O1 -Wall -Wextra -Werror $DRV_SAN -I"$F" -c "$DIR/driver.c" -o "$TMP_DIR/driver.o"
  "$CC_BIN" -c "$DIR/harness.S" -o "$TMP_DIR/harness.o"
fi
build_run() { # $1 asm, $2 exe; the driver's output on stdout, returns its status
  if [ "$RUN" = elf ]; then
    "$CC_BIN" -c "$1.elf.s" -o "$1.o" || return 1
    LDX="-Wl,-z,noexecstack"
  else
    "$CC_BIN" -c "$1" -o "$1.o" || return 1
    LDX=""
  fi
  # shellcheck disable=SC2086
  "$CC_BIN" $DRV_SAN "$TMP_DIR/driver.o" "$TMP_DIR/harness.o" "$1.o" -o "$2" $LDX || return 1
  "$2"
}
# run_exe <out file> <exe> <label>: runs it, then checks its last line
run_exe() {
  "$2" > "$1" || { cat "$1" >&2; fail "$3 execution"; }
  last_line "$1"
  [ "$LAST" = "p120 calls $NCALLS bad 0" ] || { cat "$1" >&2; fail "unexpected $3 driver output"; }
}
if [ -n "$RUN" ]; then
  build_run "$TMP_DIR/win.s" "$TMP_DIR/p120 drv" > "$TMP_DIR/drv.out" || { cat "$TMP_DIR/drv.out" >&2; fail "Win64 execution"; }
  last_line "$TMP_DIR/drv.out"
  echo "$LAST"
  [ "$LAST" = "p120 calls $NCALLS bad 0" ] || { cat "$TMP_DIR/drv.out" >&2; fail "unexpected driver output"; }
  # runtime mutants: one xmm6 restore of p120_leaf dropped; p120_align's
  # frame 8 bytes off (alloc16 slots and %rsp misaligned)
  if build_run "$TMP_DIR/mut_run.s" "$TMP_DIR/p120 mut" > "$TMP_DIR/mut_run.out"; then
    fail "driver accepted a function that clobbers xmm6"
  fi
  set -- "$@" grep "$TMP_DIR/mut_run.out" '^BAD p120_leaf seed 1: xmm6 ' bad_leaf
  if [ "$RUN" = pe ]; then
    # Direct PE/COFF objects (default & --seh, from `p120_batch.py static`)
    # linked and executed natively on Windows.
    # shellcheck disable=SC2086
    "$CC_BIN" $DRV_SAN "$TMP_DIR/driver.o" "$TMP_DIR/harness.o" "$TMP_DIR/win_dir.obj" -o "$TMP_DIR/p120 drvdir" || fail "link direct amd64_win"
    run_exe "$TMP_DIR/drvdir.out" "$TMP_DIR/p120 drvdir" "Win64 direct --obj"
    echo "p120 direct --obj: $LAST"
    # shellcheck disable=SC2086
    "$CC_BIN" $DRV_SAN "$TMP_DIR/driver.o" "$TMP_DIR/harness.o" "$TMP_DIR/winseh_dir.obj" -o "$TMP_DIR/p120 drvdirseh" || fail "link direct amd64_win --seh"
    run_exe "$TMP_DIR/drvdirseh.out" "$TMP_DIR/p120 drvdirseh" "Win64 direct --seh --obj"
    echo "p120 direct --seh --obj: $LAST"
    if [ -n "$CLANG_BIN" ]; then
      # --seh emits MSVC/Clang inline COMDAT (`,one_only,<sym>`) for associative
      # .pdata/.xdata; assembled with clang above and run natively on Windows too.
      # shellcheck disable=SC2086
      "$CC_BIN" $DRV_SAN "$TMP_DIR/driver.o" "$TMP_DIR/harness.o" "$TMP_DIR/winseh.obj" -o "$TMP_DIR/p120 drvseh" || fail "link winseh"
      run_exe "$TMP_DIR/drvseh.out" "$TMP_DIR/p120 drvseh" "Win64 --seh"
      echo "p120 --seh: $LAST"
    elif [ "${PION_REQUIRE_COFF:-0}" = 1 ]; then
      fail "needs clang for Win64 --seh native execution (PION_REQUIRE_COFF=1)"
    fi
  fi
  if build_run "$TMP_DIR/mut_misalign.s" "$TMP_DIR/p120 mis" > "$TMP_DIR/mis.out"; then
    fail "driver accepted misaligned alloc16 slots"
  fi
  set -- "$@" grep "$TMP_DIR/mis.out" '^BAD p120_align seed 1: result ' bad_align
  done_line "p120 Win64 execution ($RUN): $NCALLS calls, 160 bytes of xmm6..xmm15 + 8 GPRs + %rsp intact, alloc16 / dynamic / call-site alignment; restore and misalignment mutants caught"
else
  echo "NOTE: p120 Win64 execution needs an x86-64 Linux or Windows host ($HOST_S/$HOST_M); structural checks only"
fi

# 2b. COFF unwind tables & final PE `/OPT:REF` link gate:
#   - With clang (Linux / macOS / MSVC Windows): assemble `--seh` text as COFF
#     and verify associative COMDAT `.pdata`/`.xdata` directly on the binary
#     (check_unwind.py --coff), catch a lying `.seh_savexmm`, and verify default
#     text emits zero unwind sections.
#   - With GNU as (x86_64-w64-mingw32-as or MSYS2 gcc): verify default text
#     assembles cleanly with zero unwind sections (p98 MinGW GC contract).
#   - With clang + lld-link: link final PE32+ images with `/OPT:REF` and verify
#     live functions keep exact 12-byte RUNTIME_FUNCTION records while dead
#     global & static functions (and their unwind tables) are GC'd, and two
#     same-named static functions in separate objects stay isolated.
# (2b-direct, the `qbe --obj` objects, ran in `p120_batch.py static`.)
GAS_AS=""
if [ "$RUN" = pe ]; then
  GAS_AS="$CC_BIN -c"
elif command -v x86_64-w64-mingw32-as >/dev/null 2>&1; then
  GAS_AS="x86_64-w64-mingw32-as"
fi
if [ -n "$CLANG_BIN" ]; then
  set -- "$@" coff "$TMP_DIR/winseh.s" "$TMP_DIR/winseh.obj" cu_clang_seh
  "$CLANG_BIN" -target x86_64-pc-windows-msvc -c "$TMP_DIR/win.s" -o "$TMP_DIR/win_clang.obj" || fail "clang assemble default win.s"
  set -- "$@" nounwind "$TMP_DIR/win_clang.obj" nu_clang_def
  "$CLANG_BIN" -target x86_64-pc-windows-msvc -c "$TMP_DIR/mut_sehlie_seh.s" -o "$TMP_DIR/mut_sehlie.obj" || fail "clang assemble sehlie mutant"
  set -- "$@" coff_lie "$TMP_DIR/mut_sehlie_seh.s" "$TMP_DIR/mut_sehlie.obj" cu_sehlie
  done_line "p120 COFF: --seh associative COMDAT .pdata/.xdata of all framed functions match prologues, default has none; lying .seh directive caught"
elif [ "${PION_REQUIRE_COFF:-0}" = 1 ]; then
  fail "needs clang targeting x86_64-pc-windows-msvc (PION_REQUIRE_COFF=1)"
else
  echo "NOTE: no clang targeting x86_64-pc-windows-msvc; skipping associative COFF unwind decode"
fi
if [ -n "$GAS_AS" ]; then
  # shellcheck disable=SC2086
  $GAS_AS "$TMP_DIR/win.s" -o "$TMP_DIR/win_gas.obj" || fail "GNU as default text"
  set -- "$@" nounwind "$TMP_DIR/win_gas.obj" nu_gas
fi
if [ -n "$CLANG_BIN" ] && [ -n "$LLD_LINK" ]; then
  # Single-object PE /OPT:REF (pe_gc.ssa): live `entry` + dead `unused` + dead
  # static `local_dead`.
  "$QBE" --seh -t amd64_win -o "$TMP_DIR/pe_gc_seh.s" "$DIR/pe_gc.ssa"
  "$QBE" -t amd64_win -o "$TMP_DIR/pe_gc_def.s" "$DIR/pe_gc.ssa"
  "$CLANG_BIN" -target x86_64-pc-windows-msvc -c "$TMP_DIR/pe_gc_seh.s" -o "$TMP_DIR/pe_gc_seh.obj"
  "$CLANG_BIN" -target x86_64-pc-windows-msvc -c "$TMP_DIR/pe_gc_def.s" -o "$TMP_DIR/pe_gc_def.obj"
  MSYS2_ARG_CONV_EXCL="*" "$LLD_LINK" /NOLOGO /entry:entry /nodefaultlib /subsystem:console /opt:ref \
    "/map:${TMP_NAT}${NAT_SEP}pe_gc_seh.map" "/out:${TMP_NAT}${NAT_SEP}pe_gc_seh.exe" "${TMP_NAT}${NAT_SEP}pe_gc_seh.obj"
  set -- "$@" pelink pe_seh 9 "$TMP_DIR/pe_gc_seh.exe" "$TMP_DIR/pe_gc_seh.map" "$TMP_DIR/pe_gc_seh.s" \
    --live entry --dead unused,local_dead --expect-entries 1
  MSYS2_ARG_CONV_EXCL="*" "$LLD_LINK" /NOLOGO /entry:entry /nodefaultlib /subsystem:console /opt:ref \
    "/map:${TMP_NAT}${NAT_SEP}pe_gc_def.map" "/out:${TMP_NAT}${NAT_SEP}pe_gc_def.exe" "${TMP_NAT}${NAT_SEP}pe_gc_def.obj"
  set -- "$@" pelink pe_def 9 "$TMP_DIR/pe_gc_def.exe" "$TMP_DIR/pe_gc_def.map" "$TMP_DIR/pe_gc_def.s" \
    --live entry --dead unused,local_dead --expect-entries 0

  # Two-object PE /OPT:REF (pe_obj1.ssa, pe_obj2.ssa): static symbol isolation
  # (`local_same` in both objs) + GC + SEH
  "$QBE" --seh -t amd64_win -o "$TMP_DIR/pe_obj1.s" "$DIR/pe_obj1.ssa"
  "$QBE" --seh -t amd64_win -o "$TMP_DIR/pe_obj2.s" "$DIR/pe_obj2.ssa"
  "$CLANG_BIN" -target x86_64-pc-windows-msvc -c "$TMP_DIR/pe_obj1.s" -o "$TMP_DIR/pe_obj1.obj"
  "$CLANG_BIN" -target x86_64-pc-windows-msvc -c "$TMP_DIR/pe_obj2.s" -o "$TMP_DIR/pe_obj2.obj"
  MSYS2_ARG_CONV_EXCL="*" "$LLD_LINK" /NOLOGO /entry:entry /nodefaultlib /subsystem:console /opt:ref \
    "/map:${TMP_NAT}${NAT_SEP}pe_two.map" "/out:${TMP_NAT}${NAT_SEP}pe_two.exe" \
    "${TMP_NAT}${NAT_SEP}pe_obj1.obj" "${TMP_NAT}${NAT_SEP}pe_obj2.obj"
  set -- "$@" pelink pe_two 12 "$TMP_DIR/pe_two.exe" "$TMP_DIR/pe_two.map" \
    --asm "$TMP_DIR/pe_obj1.s" --asm "$TMP_DIR/pe_obj2.s" \
    --live entry,call_obj2,local_same:2 --dead unused,local_dead,local_dead2 --expect-entries 4

  # Also link direct-emitted COFF objects with lld-link /OPT:REF (single-obj + two-obj static isolation)!
  "$QBE" --seh -t amd64_win --obj -o "$TMP_DIR/pe_gc_seh_dir.obj" "$DIR/pe_gc.ssa"
  "$QBE" -t amd64_win --obj -o "$TMP_DIR/pe_gc_def_dir.obj" "$DIR/pe_gc.ssa"
  MSYS2_ARG_CONV_EXCL="*" "$LLD_LINK" /NOLOGO /entry:entry /nodefaultlib /subsystem:console /opt:ref \
    "/map:${TMP_NAT}${NAT_SEP}pe_gc_seh_dir.map" "/out:${TMP_NAT}${NAT_SEP}pe_gc_seh_dir.exe" "${TMP_NAT}${NAT_SEP}pe_gc_seh_dir.obj"
  set -- "$@" pelink pe_seh_dir 9 "$TMP_DIR/pe_gc_seh_dir.exe" "$TMP_DIR/pe_gc_seh_dir.map" "$TMP_DIR/pe_gc_seh.s" \
    --live entry --dead unused,local_dead --expect-entries 1
  MSYS2_ARG_CONV_EXCL="*" "$LLD_LINK" /NOLOGO /entry:entry /nodefaultlib /subsystem:console /opt:ref \
    "/map:${TMP_NAT}${NAT_SEP}pe_gc_def_dir.map" "/out:${TMP_NAT}${NAT_SEP}pe_gc_def_dir.exe" "${TMP_NAT}${NAT_SEP}pe_gc_def_dir.obj"
  set -- "$@" pelink pe_def_dir 9 "$TMP_DIR/pe_gc_def_dir.exe" "$TMP_DIR/pe_gc_def_dir.map" "$TMP_DIR/pe_gc_def.s" \
    --live entry --dead unused,local_dead --expect-entries 0
  "$QBE" --seh -t amd64_win --obj -o "$TMP_DIR/pe_obj1_dir.obj" "$DIR/pe_obj1.ssa"
  "$QBE" --seh -t amd64_win --obj -o "$TMP_DIR/pe_obj2_dir.obj" "$DIR/pe_obj2.ssa"
  MSYS2_ARG_CONV_EXCL="*" "$LLD_LINK" /NOLOGO /entry:entry /nodefaultlib /subsystem:console /opt:ref \
    "/map:${TMP_NAT}${NAT_SEP}pe_two_dir.map" "/out:${TMP_NAT}${NAT_SEP}pe_two_dir.exe" \
    "${TMP_NAT}${NAT_SEP}pe_obj1_dir.obj" "${TMP_NAT}${NAT_SEP}pe_obj2_dir.obj"
  set -- "$@" pelink pe_two_dir 12 "$TMP_DIR/pe_two_dir.exe" "$TMP_DIR/pe_two_dir.map" \
    --asm "$TMP_DIR/pe_obj1.s" --asm "$TMP_DIR/pe_obj2.s" \
    --live entry,call_obj2,local_same:2 --dead unused,local_dead,local_dead2 --expect-entries 4
  done_line "p120 PE /OPT:REF: single-obj exc_dir=0x0c (1 entry, dead GC'd) + two-obj static isolation exc_dir=0x30 (4 entries, 0 collisions) [clang + direct --obj]"
elif [ "${PION_REQUIRE_PE_LINK:-0}" = 1 ]; then
  fail "needs clang + lld-link for PE /OPT:REF gate (PION_REQUIRE_PE_LINK=1)"
else
  echo "NOTE: clang or lld-link unavailable; skipping linked PE /OPT:REF unwind gate"
fi

# 2c. Win64 outgoing-arg preallocation & aggregate ABI adversarial suite
# (gen_prealloc_adv.py; frames and layout checked in `p120_batch.py static`):
#   - dead dynamic allocs after ABI (blit 0, empty struct) -> must keep %rbp
#   - 1/2/4/8-byte structs on stack (8-byte slots, narrow loads, clear of alloc16)
#   - 24-byte indirect aggregate copies (16-byte aligned in %rsp and vararg %rbp)
#   - multi-block loops, 7 incoming args, sret + 9-arg call, vararg, recursion,
#     and 600-arg (>4096 B) preallocated outgoing area with chkstk.
ADV_DIR="$TMP_DIR/adv"
if [ -n "$CLANG_BIN" ]; then
  "$CLANG_BIN" -target x86_64-pc-windows-msvc -c "$ADV_DIR/adv_seh.s" -o "$ADV_DIR/adv_seh.obj" || fail "clang assemble adv_seh.s"
  set -- "$@" coff "$ADV_DIR/adv_seh.s" "$ADV_DIR/adv_seh.obj" cu_adv
fi
adv_run() { # <exe> <label>
  "$1" > "$1.out" || { cat "$1.out" >&2; fail "run $2"; }
  last_line "$1.out"
  [ "$LAST" = "p120 prealloc_adv bad 0" ] || { cat "$1.out" >&2; fail "$2 mismatch"; }
}
if [ "$RUN" = pe ]; then
  "$CC_BIN" -std=c99 -O1 -Wall -Wextra -Werror "$ADV_DIR/adv_drv.c" "$ADV_DIR/adv.s" -o "$ADV_DIR/adv.exe" || fail "build prealloc_adv"
  adv_run "$ADV_DIR/adv.exe" prealloc_adv
  if [ -n "$CLANG_BIN" ]; then
    "$CC_BIN" -std=c99 -O1 -Wall -Wextra -Werror "$ADV_DIR/adv_drv.c" "$ADV_DIR/adv_seh.obj" -o "$ADV_DIR/adv_seh.exe" || fail "build prealloc_adv --seh"
    adv_run "$ADV_DIR/adv_seh.exe" "prealloc_adv --seh"
  fi
  done_line "p120 prealloc_adv: 15 adversarial Win64 functions OK (frames, COFF unwind, default + --seh native execution)"
else
  done_line "p120 prealloc_adv: 15 adversarial Win64 functions OK (frames + asm layout; native PE execution skipped on $HOST_S/$HOST_M)"
fi

# 6. Repeated ABI queries in each build reuse the driver's answer. The
# next process must probe again even with the same driver path and CAS.
# Use a host executable because native Windows cannot launch a shell script.
# (No PION_WIN_ABI from the environment: each build below sets its own.)
if [ -n "$DM_PID" ]; then
  wait "$DM_PID" || DM_RC=$?
  DM_PID=""
  cat "$DM/lane.log"
  [ "$DM_RC" -eq 0 ] || fail "dumpmachine lane failed (exit $DM_RC)"
else
  run_dumpmachine
fi
SEH_PROC_RE='^[ \t\r\f\v]*\.seh_proc '
set -- "$@" grep "$DM/m1.s" "$SEH_PROC_RE" dm_m1
set -- "$@" coff "$DM/m1.s" "$DM/m1.o" dm_m1o
set -- "$@" grep "$DM/pkg.s" "$SEH_PROC_RE" dm_pkg
set -- "$@" nogrep "$DM/g1.s" .seh_ dm_g1
set -- "$@" nounwind "$DM/g1.o" dm_g1o
set -- "$@" nogrep "$DM/pkg_g.s" .seh_ dm_pkg_g
set -- "$@" same "$DM/m1.s" "$DM/m2.s" dm_m2
set -- "$@" grep "$DM/e1.s" "$SEH_PROC_RE" dm_e1
set -- "$@" nogrep "$DM/e2.s" .seh_ dm_e2

# 5. (native half) Mixed alloc4 + alloc8 (+ alloc16) frames executed: the
# text and `--obj` of the host's own target.
if [ "$RUN" = elf ]; then
  "$QBE" -t amd64_sysv --obj -o "$TMP_DIR/mix_sysv.o" "$TMP_DIR/mix_alloc.ssa"
  "$CC_BIN" -std=c99 -O1 "$TMP_DIR/mix_drv.c" "$TMP_DIR/mix_amd64_sysv.s" -Wl,-z,noexecstack -o "$TMP_DIR/mix_txt"
  "$TMP_DIR/mix_txt" || fail "amd64_sysv text mix_alloc alignment"
  "$CC_BIN" -std=c99 -O1 "$TMP_DIR/mix_drv.c" "$TMP_DIR/mix_sysv.o" -Wl,-z,noexecstack -o "$TMP_DIR/mix_obj"
  "$TMP_DIR/mix_obj" || fail "amd64_sysv --obj mix_alloc alignment"
elif [ "$RUN" = pe ]; then
  "$CC_BIN" -std=c99 -O1 "$TMP_DIR/mix_drv.c" "$TMP_DIR/mix_amd64_win.s" -o "$TMP_DIR/mix_win"
  "$TMP_DIR/mix_win" || fail "amd64_win text mix_alloc alignment"
  if [ -n "$CLANG_BIN" ]; then
    "$QBE" --seh -t amd64_win -o "$TMP_DIR/mix_amd64_win_seh.s" "$TMP_DIR/mix_alloc.ssa"
    "$CLANG_BIN" -target x86_64-pc-windows-msvc -c "$TMP_DIR/mix_amd64_win_seh.s" -o "$TMP_DIR/mix_amd64_win_seh.o"
    "$CC_BIN" -std=c99 -O1 "$TMP_DIR/mix_drv.c" "$TMP_DIR/mix_amd64_win_seh.o" -o "$TMP_DIR/mix_winseh"
    "$TMP_DIR/mix_winseh" || fail "amd64_win --seh mix_alloc alignment"
  fi
elif [ "$HOST_S/$HOST_M" = "Darwin/arm64" ] && [ "${PION_OFFLOAD_ONLY:-0}" != 1 ]; then
  "$QBE" -t arm64_apple --obj -o "$TMP_DIR/mix_arm64.o" "$TMP_DIR/mix_alloc.ssa"
  "$CC_BIN" -std=c99 -O1 "$TMP_DIR/mix_drv.c" "$TMP_DIR/mix_arm64_apple.s" -o "$TMP_DIR/mix_txt"
  "$TMP_DIR/mix_txt" || fail "arm64_apple text mix_alloc alignment"
  "$CC_BIN" -std=c99 -O1 "$TMP_DIR/mix_drv.c" "$TMP_DIR/mix_arm64.o" -o "$TMP_DIR/mix_obj"
  "$TMP_DIR/mix_obj" || fail "arm64_apple --obj mix_alloc alignment"
fi

# The checks of everything cc / clang / lld-link built above, in one process.
python3 -SE "$DIR/p120_batch.py" verify "$@"
printf '%s' "$DONE"
if [ "$SKIP_SEED" = 1 ]; then
  echo "p120 benchmarks (seed skipped on $HOST_S/$HOST_M): amd64_win frames OK; amd64_sysv without xmm saves; xmm0..xmm5-only code saves nothing; mixed alloc4+alloc8(+alloc16) aligned across all 6 targets"
else
  echo "p120 benchmarks + seed: amd64_win frames OK; amd64_sysv without xmm saves; xmm0..xmm5-only code saves nothing; mixed alloc4+alloc8(+alloc16) aligned across all 6 targets"
fi
echo "p120 OK"
