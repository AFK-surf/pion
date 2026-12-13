#!/bin/sh
# P120: Microsoft x64 frames in QBE `amd64_win`
# (Lean: tests/lean/proofs/QbeWin64XmmCalleeSaved.lean).
#   amd64/winabi.c / targ.c   only xmm0..xmm5 are caller-saved
#             (`amd64_winabi_rsave`), values live across calls may stay in
#             xmm6..xmm14; vastart addresses the caller's home slot; call
#             return / argument register counts fixed;
#   amd64/emit.c   `winabi_prologue`: pushes, one `subq` (pages probed below
#             %rsp first), `movq %rsp, %rbp` (frame offset 0), 128-bit `movups`
#             saves of the used xmm6..xmm14 and the emitter's xmm15 scratch
#             (`winabi_uses_xmm15`), all described by `.seh_*` directives
#             (.pdata / .xdata); %rsp 16-byte aligned after every prologue;
#             epilogues restore from the frame base, `leaq fsz(%rbp), %rsp` /
#             `addq`, pops;
#   {amd64,arm64,rv64}/isel.c   fixed allocs laid out from largest alignment
#             down and the slot area padded to the max alloc alignment (an
#             alloc16 after an alloc4, or alloc8 after alloc4 in top-down
#             frames, used to land 4 bytes off).
# Verifies:
#   1. gen_il.py fixture.ssa, 25 Win64 functions: a leaf with > 18 live
#      doubles, stack arguments and an alloc16 slot; a non-leaf keeping 10
#      doubles across two calls; varargs; a dynamic alloca; 8 KB frames (leaf
#      %rsp and non-leaf %rsp, probed); the three xmm15 scratch forms; a
#      function touching only xmm0..xmm5; mixed alloc4 / alloc8 / alloc16;
#      dynamic allocas behind 0..7 pushed GPRs; the call-site %rsp of callees
#      (p120_rsp). check_frames.py checks the prologue / epilogue shape, the
#      saved set (exactly the xmm6..xmm15 the body uses), disjoint 16-byte
#      aligned save cells clear of every frame access, alignment, matching
#      restores and pops; 10 mutants (dropped / moved / overlapping restore,
#      missing save, wrong addq, missing dynalloc reset, undescribed push,
#      misaligned frame, lying .seh_savexmm, the pre-fix output) are rejected.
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
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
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

# macOS ARM64 runs only what it alone can: the mixed alloc4 / alloc8 / alloc16
# frames of arm64_apple executed natively (text through the system assembler,
# and `--obj`). Everything else here reads QBE text or object output, which is
# the same on every host, and runs on Linux (x86-64 hosts also execute the
# Win64 frames). PION_P120_ALL=1 runs every section on macOS too; with
# PION_OFFLOAD_ONLY=1 (daily backstop) the native arm64_apple mix_alloc
# execution is skipped because the merge queue already ran it.
if [ "$(uname -s)/$(uname -m)" = "Darwin/arm64" ] && [ "${PION_P120_ALL:-0}" != 1 ] && [ "${PION_OFFLOAD_ONLY:-0}" != 1 ]; then
  "$QBE" -t arm64_apple -o "$TMP_DIR/mix_arm64_apple.s" "$DIR/mix_alloc.ssa"
  "$QBE" -t arm64_apple --obj -o "$TMP_DIR/mix_arm64.o" "$DIR/mix_alloc.ssa"
  "$CC_BIN" -std=c99 -O1 "$DIR/mix_drv.c" "$TMP_DIR/mix_arm64_apple.s" -o "$TMP_DIR/mix_txt"
  "$TMP_DIR/mix_txt" || fail "arm64_apple text mix_alloc alignment"
  "$CC_BIN" -std=c99 -O1 "$DIR/mix_drv.c" "$TMP_DIR/mix_arm64.o" -o "$TMP_DIR/mix_obj"
  "$TMP_DIR/mix_obj" || fail "arm64_apple --obj mix_alloc alignment"
  echo "p120 OK (macOS ARM64: native arm64_apple mixed-alloc frames, text and --obj; the host-independent sections run on Linux)"
  exit 0
fi

F="$TMP_DIR/fix dir"
python3 -E "$DIR/gen_il.py" "$F"
[ "$(wc -l < "$F/expect.txt" | tr -d ' ')" -eq 25 ] || fail "expect.txt length"
NCALLS=$(sed -n 's/^#define P120_NCALLS \([0-9]*\)$/\1/p' "$F/cases.h")
[ "$NCALLS" -eq 198 ] || fail "cases.h: $NCALLS calls, want 198"

# 1. Structure of the amd64_win text, default (no unwind directives, what
# MinGW builds use) and --seh (MSVC / lld-link builds): the same layout.
"$QBE" -t amd64_win -o "$TMP_DIR/win.s" "$F/fixture.ssa"
"$QBE" --seh -t amd64_win -o "$TMP_DIR/winseh.s" "$F/fixture.ssa"
python3 -E "$DIR/check_frames.py" "$TMP_DIR/win.s" "$F/expect.txt" --report "$TMP_DIR/frames.txt"
python3 -E "$DIR/check_frames.py" "$TMP_DIR/winseh.s" "$F/expect.txt" --seh --report "$TMP_DIR/frames_seh.txt"
cmp "$TMP_DIR/frames.txt" "$TMP_DIR/frames_seh.txt" || fail "--seh changed a frame"
python3 -E - "$TMP_DIR/winseh.s" "$TMP_DIR/win.s" <<'PYEOF' \
  || fail "--seh text minus its .seh_* lines and COMDAT key differs from the default text"
import re, sys
# Normalize `--seh`'s inline COFF COMDAT (`.section .text,"xr",one_only,sym`)
# to the default MinGW form (`.section .text$sym,"xr"` + `.linkonce one_only`)
# and drop `.seh_*` directives: every instruction in every function must match.
comdat_re = re.compile(rb'^(\.section \.(?:text|rdata|data|bss)),("[a-z]+"),one_only,([^,\r\n]+)(\r?\n)$')
seh = []
for ln in open(sys.argv[1], 'rb'):
    if ln.lstrip().startswith(b'.seh_'):
        continue
    m = comdat_re.match(ln)
    if m:
        nl = m.group(4)
        seh.append(m.group(1) + b'$' + m.group(3) + b',' + m.group(2) + nl)
        seh.append(b'.linkonce one_only' + nl)
    else:
        seh.append(ln)
base = list(open(sys.argv[2], 'rb'))
if seh != base:
    raise SystemExit(1)
PYEOF
if grep -q '\.seh_' "$TMP_DIR/win.s"; then fail "default amd64_win text has .seh_* directives"; fi
if python3 -E "$DIR/check_frames.py" "$TMP_DIR/win.s" "$F/expect.txt" --seh > /dev/null; then
  fail "check_frames.py --seh accepted text without unwind directives"
fi
if python3 -E "$DIR/check_frames.py" "$TMP_DIR/winseh.s" "$F/expect.txt" > /dev/null; then
  fail "check_frames.py accepted .seh_* directives without --seh"
fi
# dynamic allocations behind 1, 3 and 5 pushed GPRs (plus %rbp) are covered
for N in 1 3 5; do
  awk -v n="$N" '$1 ~ /^p120_dynpush/ && $4 == n {f = 1} END {exit !f}' "$TMP_DIR/frames.txt" \
    || fail "no p120_dynpush function with $N pushed GPRs"
done
NMUT=$(python3 -E - "$DIR" "$TMP_DIR" "$F/expect.txt" <<'PYEOF'
import os, sys
sys.path.insert(0, sys.argv[1])
import check_frames, mutate

tmp_dir, expect_path = sys.argv[2], sys.argv[3]
batches = [
    (os.path.join(tmp_dir, "win.s"), "", [],
     ["norestore", "nosave15", "moved", "overlap", "badadd", "nodynreset", "misalign", "nosave"]),
    (os.path.join(tmp_dir, "winseh.s"), "_seh", ["--seh"],
     ["norestore", "nosave15", "moved", "overlap", "badadd", "nodynreset", "nosehpush", "misalign", "sehlie", "nosave"]),
]
nmut = 0
for src, sfx, mode_flags, kinds in batches:
    for k in kinds:
        dst = os.path.join(tmp_dir, f"mut_{k}{sfx}.s")
        mutate.mutate_file(k, src, dst)
        try:
            check_frames.run_args([dst, expect_path] + mode_flags)
        except check_frames.CheckError as e:
            if not str(e).startswith("FAIL: check_frames"):
                sys.exit(f"FAIL: p120 mutant {k}{sfx}: no checker diagnostic: {e}")
            nmut += 1
        else:
            sys.exit(f"FAIL: p120 check_frames.py accepted mutant {k}{sfx}")
print(nmut)
PYEOF
) || fail "mutants batch"
[ "$NMUT" -eq 18 ] || fail "$NMUT mutants, want 18"
echo "p120 check_frames: default + --seh fixture OK, $NMUT mutants rejected"

# 2. Execute on x86-64 hosts.
HOST_S="$(uname -s)"
HOST_M="$(uname -m)"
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
  _cbin=""
  if command -v "$cand" >/dev/null 2>&1; then
    _cbin="$(command -v "$cand")"
  elif [ -x "$cand" ]; then
    _cbin="$cand"
  fi
  if [ -n "$_cbin" ]; then
    if "$_cbin" --target=x86_64-pc-windows-msvc -c "$TMP_DIR/clang_probe.s" -o "$TMP_DIR/clang_probe.obj" 2>/dev/null; then
      CLANG_BIN="$_cbin"
      break
    fi
  fi
done
LLD_LINK=""
for cand in lld-link lld-link-21 lld-link-20 lld-link-19 lld-link-18 \
    /usr/lib/llvm-21/bin/lld-link /usr/lib/llvm-19/bin/lld-link /usr/lib/llvm-18/bin/lld-link \
    "/c/Program Files/LLVM/bin/lld-link.exe"; do
  if command -v "$cand" >/dev/null 2>&1; then
    LLD_LINK="$(command -v "$cand")"
    break
  elif [ -x "$cand" ]; then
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
if printf 'int main(void){return 0;}\n' | "$CC_BIN" -x c - -fsanitize=undefined -fno-sanitize-recover=all \
  -o "$TMP_DIR/ubsan_probe" 2>/dev/null && "$TMP_DIR/ubsan_probe"; then
  DRV_SAN="-fsanitize=undefined -fno-sanitize-recover=all"
elif [ -n "$RUN" ] && [ "${PION_REQUIRE_SANITIZERS:-0}" = 1 ]; then
  fail "needs UBSan for the C driver (PION_REQUIRE_SANITIZERS=1) but $CC_BIN cannot build one"
fi
if [ -n "$RUN" ]; then
  # shellcheck disable=SC2086
  "$CC_BIN" -std=c99 -O1 -Wall -Wextra -Werror $DRV_SAN -I"$F" -c "$DIR/driver.c" -o "$TMP_DIR/driver.o"
  "$CC_BIN" -c "$DIR/harness.S" -o "$TMP_DIR/harness.o"
fi
build_run() { # $1 asm, $2 exe; prints the driver output, returns its status
  rm -f "$1.o" "$2"
  if [ "$RUN" = elf ]; then
    python3 -E "$DIR/to_elf.py" "$1" "$1.elf.s" || return 1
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
if [ -n "$RUN" ]; then
  OUT=$(build_run "$TMP_DIR/win.s" "$TMP_DIR/p120 drv") || { echo "$OUT" >&2; fail "Win64 execution"; }
  LAST_LINE=$(printf '%s\n' "$OUT" | tr -d '\r' | tail -n 1)
  echo "$LAST_LINE"
  [ "$LAST_LINE" = "p120 calls $NCALLS bad 0" ] || { echo "$OUT" >&2; fail "unexpected driver output"; }
  # runtime mutants: one xmm6 restore of p120_leaf dropped; p120_align's
  # frame 8 bytes off (alloc16 slots and %rsp misaligned)
  python3 -E - "$TMP_DIR/win.s" "$TMP_DIR/mut_run.s" <<'PYEOF' || fail "runtime mutant is not a mutant"
import re, sys
out, on, dropped = [], False, False
for ln in open(sys.argv[1], 'r', newline=''):
    s = ln.rstrip('\r\n')
    if s == 'p120_leaf:':
        on = True
    if on and not dropped and re.fullmatch(r'\tmovups -?\d+\(%rsp\), %xmm6', s):
        dropped = True
        continue
    out.append(ln)
if not dropped:
    raise SystemExit(1)
open(sys.argv[2], 'w', newline='').writelines(out)
PYEOF
  if MOUT=$(build_run "$TMP_DIR/mut_run.s" "$TMP_DIR/p120 mut"); then
    fail "driver accepted a function that clobbers xmm6"
  fi
  printf '%s\n' "$MOUT" | tr -d '\r' | grep -q '^BAD p120_leaf seed 1: xmm6 ' || { echo "$MOUT" >&2; fail "runtime mutant: no xmm6 report"; }
  if [ "$RUN" = pe ]; then
    # Direct PE/COFF object emission (default & --seh) linked and executed natively on Windows!
    "$QBE" -t amd64_win --obj -o "$TMP_DIR/win_direct.obj" "$F/fixture.ssa" || fail "qbe direct amd64_win --obj"
    # shellcheck disable=SC2086
    "$CC_BIN" $DRV_SAN "$TMP_DIR/driver.o" "$TMP_DIR/harness.o" "$TMP_DIR/win_direct.obj" -o "$TMP_DIR/p120 drvdir" || fail "link direct amd64_win"
    OUT=$("$TMP_DIR/p120 drvdir") || { echo "$OUT" >&2; fail "Win64 direct --obj execution"; }
    LAST_DIR=$(printf '%s\n' "$OUT" | tr -d '\r' | tail -n 1)
    echo "p120 direct --obj: $LAST_DIR"
    [ "$LAST_DIR" = "p120 calls $NCALLS bad 0" ] || { echo "$OUT" >&2; fail "unexpected direct --obj driver output"; }

    "$QBE" --seh -t amd64_win --obj -o "$TMP_DIR/winseh_direct.obj" "$F/fixture.ssa" || fail "qbe direct amd64_win --seh --obj"
    # shellcheck disable=SC2086
    "$CC_BIN" $DRV_SAN "$TMP_DIR/driver.o" "$TMP_DIR/harness.o" "$TMP_DIR/winseh_direct.obj" -o "$TMP_DIR/p120 drvdirseh" || fail "link direct amd64_win --seh"
    OUT=$("$TMP_DIR/p120 drvdirseh") || { echo "$OUT" >&2; fail "Win64 direct --seh --obj execution"; }
    LAST_DIRSEH=$(printf '%s\n' "$OUT" | tr -d '\r' | tail -n 1)
    echo "p120 direct --seh --obj: $LAST_DIRSEH"
    [ "$LAST_DIRSEH" = "p120 calls $NCALLS bad 0" ] || { echo "$OUT" >&2; fail "unexpected direct --seh --obj driver output"; }

    if [ -n "$CLANG_BIN" ]; then
      # --seh emits MSVC/Clang inline COMDAT (`,one_only,<sym>`) for associative
      # .pdata/.xdata; assemble with clang and run natively on Windows too.
      "$CLANG_BIN" -target x86_64-pc-windows-msvc -c "$TMP_DIR/winseh.s" -o "$TMP_DIR/winseh.s.o" || fail "clang assemble winseh.s"
      # shellcheck disable=SC2086
      "$CC_BIN" $DRV_SAN "$TMP_DIR/driver.o" "$TMP_DIR/harness.o" "$TMP_DIR/winseh.s.o" -o "$TMP_DIR/p120 drvseh" || fail "link winseh"
      OUT=$("$TMP_DIR/p120 drvseh") || { echo "$OUT" >&2; fail "Win64 --seh execution"; }
      LAST_SEH=$(printf '%s\n' "$OUT" | tr -d '\r' | tail -n 1)
      echo "p120 --seh: $LAST_SEH"
      [ "$LAST_SEH" = "p120 calls $NCALLS bad 0" ] || { echo "$OUT" >&2; fail "unexpected --seh driver output"; }
    elif [ "${PION_REQUIRE_COFF:-0}" = 1 ]; then
      fail "needs clang for Win64 --seh native execution (PION_REQUIRE_COFF=1)"
    fi
  fi
  if MOUT=$(build_run "$TMP_DIR/mut_misalign.s" "$TMP_DIR/p120 mis"); then
    fail "driver accepted misaligned alloc16 slots"
  fi
  printf '%s\n' "$MOUT" | tr -d '\r' | grep -q '^BAD p120_align seed 1: result ' || { echo "$MOUT" >&2; fail "runtime mutant: no p120_align report"; }
  echo "p120 Win64 execution ($RUN): $NCALLS calls, 160 bytes of xmm6..xmm15 + 8 GPRs + %rsp intact, alloc16 / dynamic / call-site alignment; restore and misalignment mutants caught"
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
GAS_AS=""
if [ "$RUN" = pe ]; then
  GAS_AS="$CC_BIN -c"
elif command -v x86_64-w64-mingw32-as >/dev/null 2>&1; then
  GAS_AS="x86_64-w64-mingw32-as"
fi
# 2b-direct: Direct PE/COFF emission (`qbe -t amd64_win [--seh] --obj`) requires zero external assembler:
# always verify associative COMDAT `.pdata`/`.xdata` unwind tables, default no-unwind, and BIGOBJ (>65,279 sections)!
"$QBE" --seh -t amd64_win --obj -o "$TMP_DIR/winseh_dir.obj" "$F/fixture.ssa" || fail "qbe direct --seh --obj fixture"
python3 -E "$DIR/check_unwind.py" --coff "$TMP_DIR/winseh.s" "$TMP_DIR/winseh_dir.obj" || fail "direct COFF unwind tables"
"$QBE" -t amd64_win --obj -o "$TMP_DIR/win_dir.obj" "$F/fixture.ssa" || fail "qbe direct --obj fixture"
python3 -E "$DIR/check_unwind.py" --no-unwind "$TMP_DIR/win_dir.obj" || fail "direct default amd64_win object has unwind data"
python3 -E - "$QBE" "$TMP_DIR/amd64_big.ssa" "$TMP_DIR/amd64_big.obj" <<'PYEOF' || fail "amd64_win BIGOBJ >65,279 sections"
import struct, subprocess, sys
qbe, ssa, obj = sys.argv[1:4]
with open(ssa, 'w') as f:
    for i in range(22000):
        f.write(f"export function w $bf{i}() {{\n@s\n\tcall $ext()\n\tret {i & 7}\n}}\n")
subprocess.run([qbe, '--seh', '-t', 'amd64_win', '--obj', '-o', obj, ssa], check=True)
hdr = open(obj, 'rb').read(64)
sig1, sig2, ver, mach = struct.unpack_from('<HHHH', hdr, 0)
nsecs, psym, nsyms = struct.unpack_from('<III', hdr, 44)
assert (sig1, sig2, ver, mach) == (0, 0xffff, 2, 0x8664), (sig1, sig2, ver, mach)
assert nsecs == 66000, nsecs
PYEOF
echo "p120 direct COFF: --seh associative COMDAT .pdata/.xdata OK, default has none, BIGOBJ 66,000 sections OK"

if [ -n "$CLANG_BIN" ]; then
  "$CLANG_BIN" -target x86_64-pc-windows-msvc -c "$TMP_DIR/winseh.s" -o "$TMP_DIR/winseh.obj" || fail "clang assemble winseh.s"
  python3 -E "$DIR/check_unwind.py" --coff "$TMP_DIR/winseh.s" "$TMP_DIR/winseh.obj" || fail "COFF unwind tables"
  "$CLANG_BIN" -target x86_64-pc-windows-msvc -c "$TMP_DIR/win.s" -o "$TMP_DIR/win_clang.obj" || fail "clang assemble default win.s"
  python3 -E "$DIR/check_unwind.py" --no-unwind "$TMP_DIR/win_clang.obj" || fail "default amd64_win object has unwind data"
  "$CLANG_BIN" -target x86_64-pc-windows-msvc -c "$TMP_DIR/mut_sehlie_seh.s" -o "$TMP_DIR/mut_sehlie.obj" || fail "clang assemble sehlie mutant"
  if python3 -E "$DIR/check_unwind.py" --coff "$TMP_DIR/mut_sehlie_seh.s" "$TMP_DIR/mut_sehlie.obj" > "$TMP_DIR/sehlie.log" 2>&1; then
    fail "check_unwind.py accepted a .seh_savexmm offset that differs from the store"
  fi
  grep -q '^FAIL: check_unwind' "$TMP_DIR/sehlie.log" || { cat "$TMP_DIR/sehlie.log" >&2; fail "sehlie: no unwind diagnostic"; }
  echo "p120 COFF: --seh associative COMDAT .pdata/.xdata of all framed functions match prologues, default has none; lying .seh directive caught"
elif [ "${PION_REQUIRE_COFF:-0}" = 1 ]; then
  fail "needs clang targeting x86_64-pc-windows-msvc (PION_REQUIRE_COFF=1)"
else
  echo "NOTE: no clang targeting x86_64-pc-windows-msvc; skipping associative COFF unwind decode"
fi
if [ -n "$GAS_AS" ]; then
  # shellcheck disable=SC2086
  $GAS_AS "$TMP_DIR/win.s" -o "$TMP_DIR/win_gas.obj" || fail "GNU as default text"
  python3 -E "$DIR/check_unwind.py" --no-unwind "$TMP_DIR/win_gas.obj" || fail "default GNU as amd64_win object has unwind data"
fi
if [ -n "$CLANG_BIN" ] && [ -n "$LLD_LINK" ]; then
  # Single-object PE /OPT:REF: live `entry` + dead `unused` + dead static `local_dead`
  cat > "$TMP_DIR/pe_gc.ssa" <<'SSAEOF'
export function d $entry(d %a, d %b) {
@start
	%r =d div %b, %a
	ret %r
}
export function d $unused(d %a, d %b) {
@start
	%r =d div %b, %a
	ret %r
}
function d $local_dead(d %a, d %b) {
@start
	%r =d div %b, %a
	ret %r
}
SSAEOF
  "$QBE" --seh -t amd64_win -o "$TMP_DIR/pe_gc_seh.s" "$TMP_DIR/pe_gc.ssa"
  "$QBE" -t amd64_win -o "$TMP_DIR/pe_gc_def.s" "$TMP_DIR/pe_gc.ssa"
  "$CLANG_BIN" -target x86_64-pc-windows-msvc -c "$TMP_DIR/pe_gc_seh.s" -o "$TMP_DIR/pe_gc_seh.obj"
  "$CLANG_BIN" -target x86_64-pc-windows-msvc -c "$TMP_DIR/pe_gc_def.s" -o "$TMP_DIR/pe_gc_def.obj"
  MSYS2_ARG_CONV_EXCL="*" "$LLD_LINK" /NOLOGO /entry:entry /nodefaultlib /subsystem:console /opt:ref \
    "/map:${TMP_NAT}${NAT_SEP}pe_gc_seh.map" "/out:${TMP_NAT}${NAT_SEP}pe_gc_seh.exe" "${TMP_NAT}${NAT_SEP}pe_gc_seh.obj"
  python3 -E "$DIR/check_unwind.py" --pe-link "$TMP_DIR/pe_gc_seh.exe" "$TMP_DIR/pe_gc_seh.map" "$TMP_DIR/pe_gc_seh.s" \
    --live entry --dead unused,local_dead --expect-entries 1 || fail "PE /OPT:REF --seh"
  MSYS2_ARG_CONV_EXCL="*" "$LLD_LINK" /NOLOGO /entry:entry /nodefaultlib /subsystem:console /opt:ref \
    "/map:${TMP_NAT}${NAT_SEP}pe_gc_def.map" "/out:${TMP_NAT}${NAT_SEP}pe_gc_def.exe" "${TMP_NAT}${NAT_SEP}pe_gc_def.obj"
  python3 -E "$DIR/check_unwind.py" --pe-link "$TMP_DIR/pe_gc_def.exe" "$TMP_DIR/pe_gc_def.map" "$TMP_DIR/pe_gc_def.s" \
    --live entry --dead unused,local_dead --expect-entries 0 || fail "PE /OPT:REF default"

  # Two-object PE /OPT:REF: static symbol isolation (`local_same` in both objs) + GC + SEH
  cat > "$TMP_DIR/pe_obj1.ssa" <<'SSAEOF'
export function d $entry(d %a, d %b) {
@start
	%x =d call $local_same(d %a, d %b)
	%y =d call $call_obj2(d %x, d %b)
	%r =d div %y, %a
	ret %r
}
function d $local_same(d %a, d %b) {
@start
	%r =d div %b, %a
	ret %r
}
export function d $unused(d %a, d %b) {
@start
	%r =d div %b, %a
	ret %r
}
function d $local_dead(d %a, d %b) {
@start
	%r =d div %b, %a
	ret %r
}
SSAEOF
  cat > "$TMP_DIR/pe_obj2.ssa" <<'SSAEOF'
export function d $call_obj2(d %a, d %b) {
@start
	%x =d call $local_same(d %a, d %b)
	%r =d div %x, %a
	ret %r
}
function d $local_same(d %a, d %b) {
@start
	%t =d add %b, d_1.0
	%r =d div %t, %a
	ret %r
}
function d $local_dead2(d %a, d %b) {
@start
	%r =d div %b, %a
	ret %r
}
SSAEOF
  "$QBE" --seh -t amd64_win -o "$TMP_DIR/pe_obj1.s" "$TMP_DIR/pe_obj1.ssa"
  "$QBE" --seh -t amd64_win -o "$TMP_DIR/pe_obj2.s" "$TMP_DIR/pe_obj2.ssa"
  "$CLANG_BIN" -target x86_64-pc-windows-msvc -c "$TMP_DIR/pe_obj1.s" -o "$TMP_DIR/pe_obj1.obj"
  "$CLANG_BIN" -target x86_64-pc-windows-msvc -c "$TMP_DIR/pe_obj2.s" -o "$TMP_DIR/pe_obj2.obj"
  MSYS2_ARG_CONV_EXCL="*" "$LLD_LINK" /NOLOGO /entry:entry /nodefaultlib /subsystem:console /opt:ref \
    "/map:${TMP_NAT}${NAT_SEP}pe_two.map" "/out:${TMP_NAT}${NAT_SEP}pe_two.exe" \
    "${TMP_NAT}${NAT_SEP}pe_obj1.obj" "${TMP_NAT}${NAT_SEP}pe_obj2.obj"
  python3 -E "$DIR/check_unwind.py" --pe-link "$TMP_DIR/pe_two.exe" "$TMP_DIR/pe_two.map" \
    --asm "$TMP_DIR/pe_obj1.s" --asm "$TMP_DIR/pe_obj2.s" \
    --live entry,call_obj2,local_same:2 --dead unused,local_dead,local_dead2 --expect-entries 4 || fail "PE two-obj /OPT:REF --seh"

  # Also link direct-emitted COFF objects with lld-link /OPT:REF (single-obj + two-obj static isolation)!
  "$QBE" --seh -t amd64_win --obj -o "$TMP_DIR/pe_gc_seh_dir.obj" "$TMP_DIR/pe_gc.ssa"
  "$QBE" -t amd64_win --obj -o "$TMP_DIR/pe_gc_def_dir.obj" "$TMP_DIR/pe_gc.ssa"
  MSYS2_ARG_CONV_EXCL="*" "$LLD_LINK" /NOLOGO /entry:entry /nodefaultlib /subsystem:console /opt:ref \
    "/map:${TMP_NAT}${NAT_SEP}pe_gc_seh_dir.map" "/out:${TMP_NAT}${NAT_SEP}pe_gc_seh_dir.exe" "${TMP_NAT}${NAT_SEP}pe_gc_seh_dir.obj"
  python3 -E "$DIR/check_unwind.py" --pe-link "$TMP_DIR/pe_gc_seh_dir.exe" "$TMP_DIR/pe_gc_seh_dir.map" "$TMP_DIR/pe_gc_seh.s" \
    --live entry --dead unused,local_dead --expect-entries 1 || fail "PE /OPT:REF direct --seh"
  MSYS2_ARG_CONV_EXCL="*" "$LLD_LINK" /NOLOGO /entry:entry /nodefaultlib /subsystem:console /opt:ref \
    "/map:${TMP_NAT}${NAT_SEP}pe_gc_def_dir.map" "/out:${TMP_NAT}${NAT_SEP}pe_gc_def_dir.exe" "${TMP_NAT}${NAT_SEP}pe_gc_def_dir.obj"
  python3 -E "$DIR/check_unwind.py" --pe-link "$TMP_DIR/pe_gc_def_dir.exe" "$TMP_DIR/pe_gc_def_dir.map" "$TMP_DIR/pe_gc_def.s" \
    --live entry --dead unused,local_dead --expect-entries 0 || fail "PE /OPT:REF direct default"
  "$QBE" --seh -t amd64_win --obj -o "$TMP_DIR/pe_obj1_dir.obj" "$TMP_DIR/pe_obj1.ssa"
  "$QBE" --seh -t amd64_win --obj -o "$TMP_DIR/pe_obj2_dir.obj" "$TMP_DIR/pe_obj2.ssa"
  MSYS2_ARG_CONV_EXCL="*" "$LLD_LINK" /NOLOGO /entry:entry /nodefaultlib /subsystem:console /opt:ref \
    "/map:${TMP_NAT}${NAT_SEP}pe_two_dir.map" "/out:${TMP_NAT}${NAT_SEP}pe_two_dir.exe" \
    "${TMP_NAT}${NAT_SEP}pe_obj1_dir.obj" "${TMP_NAT}${NAT_SEP}pe_obj2_dir.obj"
  python3 -E "$DIR/check_unwind.py" --pe-link "$TMP_DIR/pe_two_dir.exe" "$TMP_DIR/pe_two_dir.map" \
    --asm "$TMP_DIR/pe_obj1.s" --asm "$TMP_DIR/pe_obj2.s" \
    --live entry,call_obj2,local_same:2 --dead unused,local_dead,local_dead2 --expect-entries 4 || fail "PE two-obj direct /OPT:REF --seh"
  echo "p120 PE /OPT:REF: single-obj exc_dir=0x0c (1 entry, dead GC'd) + two-obj static isolation exc_dir=0x30 (4 entries, 0 collisions) [clang + direct --obj]"
elif [ "${PION_REQUIRE_PE_LINK:-0}" = 1 ]; then
  fail "needs clang + lld-link for PE /OPT:REF gate (PION_REQUIRE_PE_LINK=1)"
else
  echo "NOTE: clang or lld-link unavailable; skipping linked PE /OPT:REF unwind gate"
fi

# 2c. Win64 outgoing-arg preallocation & aggregate ABI adversarial suite:
#   - dead dynamic allocs after ABI (blit 0, empty struct) -> must keep %rbp
#   - 1/2/4/8-byte structs on stack (8-byte slots, narrow loads, clear of alloc16)
#   - 24-byte indirect aggregate copies (16-byte aligned in %rsp and vararg %rbp)
#   - multi-block loops, 7 incoming args, sret + 9-arg call, vararg, recursion,
#     and 600-arg (>4096 B) preallocated outgoing area with chkstk.
ADV_DIR="$TMP_DIR/adv"
python3 -E "$DIR/gen_prealloc_adv.py" "$ADV_DIR"
"$QBE" -t amd64_win -o "$ADV_DIR/adv.s" "$ADV_DIR/adv.ssa"
"$QBE" --seh -t amd64_win -o "$ADV_DIR/adv_seh.s" "$ADV_DIR/adv.ssa"
python3 -E "$DIR/check_frames.py" "$ADV_DIR/adv.s" "$ADV_DIR/adv_expect.txt" --report "$ADV_DIR/frames.txt"
python3 -E "$DIR/check_frames.py" "$ADV_DIR/adv_seh.s" "$ADV_DIR/adv_expect.txt" --seh --report "$ADV_DIR/frames_seh.txt"
cmp "$ADV_DIR/frames.txt" "$ADV_DIR/frames_seh.txt" || fail "prealloc_adv --seh changed a frame"
python3 -E - "$ADV_DIR/adv.s" <<'PYEOF' || fail "prealloc_adv assembly layout check"
import re, sys
text = open(sys.argv[1]).read()
def body(fn):
    m = re.search(rf'^{fn}:\n(.*?)/\* end function', text, re.M | re.S)
    assert m, f"missing {fn}"
    return m.group(1)

# 1. Small structs at args 5..8 must use 8-byte slots (32/40/48/56(%rsp)) and
#    the live alloc16 local must sit at >= 64(%rsp) (no overlap).
sr = body('adv_small_structs_rsp')
for off in (32, 40, 48, 56):
    if f'{off}(%rsp)' not in sr:
        raise SystemExit(f"adv_small_structs_rsp missing {off}(%rsp) stack slot")
# 2. Both 24-byte indirect copies in adv_agg24_rsp (%rsp) and adv_agg24_vararg (%rbp)
#    must be 16-byte aligned relative to the frame base.
for fn, base in (('adv_agg24_rsp', 'rsp'), ('adv_agg24_vararg', 'rbp')):
    b = body(fn)
    leas = [int(x) for x in re.findall(rf'leaq (\d+)\(%{base}\), %r', b)]
    bad = [x for x in leas if x % 16 != 0]
    # Note: leaq may also address the local alloc8 24 (%p/%q) or %p+8; check the
    # copies passed to ext_agg24_stack specifically (stored into 32/40(%rsp)).
    call_idx = b.index('callq ext_agg24_stack')
    pre = b[max(0, call_idx - 500):call_idx]
    copy_offs = [int(x) for x in re.findall(rf'leaq (\d+)\(%{base}\), %r\w+\n\tmovq %r\w+, (?:32|40)\(%{base}\)', pre)]
    if len(copy_offs) < 2 or any(o % 16 != 0 for o in copy_offs):
        raise SystemExit(f"{fn} indirect aggregate copy offsets misaligned: {copy_offs}")
PYEOF
if [ -n "$CLANG_BIN" ]; then
  "$CLANG_BIN" -target x86_64-pc-windows-msvc -c "$ADV_DIR/adv_seh.s" -o "$ADV_DIR/adv_seh.obj" || fail "clang assemble adv_seh.s"
  python3 -E "$DIR/check_unwind.py" --coff "$ADV_DIR/adv_seh.s" "$ADV_DIR/adv_seh.obj" || fail "prealloc_adv COFF unwind tables"
fi
if [ "$RUN" = pe ]; then
  "$CC_BIN" -std=c99 -O1 -Wall -Wextra -Werror "$ADV_DIR/adv_drv.c" "$ADV_DIR/adv.s" -o "$ADV_DIR/adv.exe" || fail "build prealloc_adv"
  ADV_OUT=$("$ADV_DIR/adv.exe") || { echo "$ADV_OUT" >&2; fail "run prealloc_adv"; }
  [ "$(printf '%s\n' "$ADV_OUT" | tr -d '\r' | tail -n 1)" = "p120 prealloc_adv bad 0" ] || { echo "$ADV_OUT" >&2; fail "prealloc_adv mismatch"; }
  if [ -n "$CLANG_BIN" ]; then
    "$CC_BIN" -std=c99 -O1 -Wall -Wextra -Werror "$ADV_DIR/adv_drv.c" "$ADV_DIR/adv_seh.obj" -o "$ADV_DIR/adv_seh.exe" || fail "build prealloc_adv --seh"
    ADV_SEH_OUT=$("$ADV_DIR/adv_seh.exe") || { echo "$ADV_SEH_OUT" >&2; fail "run prealloc_adv --seh"; }
    [ "$(printf '%s\n' "$ADV_SEH_OUT" | tr -d '\r' | tail -n 1)" = "p120 prealloc_adv bad 0" ] || { echo "$ADV_SEH_OUT" >&2; fail "prealloc_adv --seh mismatch"; }
  fi
  echo "p120 prealloc_adv: 15 adversarial Win64 functions OK (frames, COFF unwind, default + --seh native execution)"
else
  echo "p120 prealloc_adv: 15 adversarial Win64 functions OK (frames + asm layout; native PE execution skipped on $HOST_S/$HOST_M)"
fi

# 3. Real programs and the other backends (bounded parallel fan-out).
# The 3 release benchmarks (`nbody`, `spectralnorm`, `mandelbrot_mt`) always
# run on every platform (keeping native PE link checks on Windows and producing
# the 3 `.ssa` inputs for section 4). Only the 54 MB `pionc-seed.ssa.gz` check
# (100% host-independent QBE text/assembly validation already covered on Linux
# x86_64 every PR and merge-queue run) is skipped on Windows PE unless
# PION_P120_ALL=1.
SKIP_SEED=0
if [ "$RUN" = pe ] && [ "${PION_P120_ALL:-0}" != 1 ]; then
  SKIP_SEED=1
  echo "NOTE: p120 section 3 (54 MB pionc-seed.ssa.gz) skipped on Windows PE (host-independent QBE checks covered by Linux x86_64; benchmarks still run; set PION_P120_ALL=1 to run all)"
fi
python3 -E - "$PIONC" "$QBE" "$DIR" "$ROOT_DIR" "$TMP_DIR" "$CLANG_BIN" "$SKIP_SEED" <<'PYEOF' || fail "benchmarks + seed amd64_win checks"
import gzip, os, shutil, subprocess, sys
from concurrent.futures import ThreadPoolExecutor

pionc, qbe, p120_dir, root_dir, tmp_dir, clang_bin, skip_seed = sys.argv[1:8]
run_seed = (skip_seed != "1")
sys.path.insert(0, p120_dir)
import check_frames

def run_cmd(cmd, label):
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode != 0:
        sys.stderr.write(f"FAIL: p120 {label}:\n{r.stdout}\n{r.stderr}\n")
        raise SystemExit(1)

def run_bench(name):
    ssa = os.path.join(tmp_dir, f"{name}.ssa")
    out_bin = os.path.join(tmp_dir, f"{name}.bin")
    win_s = os.path.join(tmp_dir, f"{name}.win.s")
    src = os.path.join(root_dir, "benchmarks", "pion", f"{name}.pion")
    run_cmd([pionc, "build", "--release", "--emit-ssa", ssa, "-o", out_bin, src], f"build {name}")
    run_cmd([qbe, "-t", "amd64_win", "-o", win_s, ssa], f"qbe {name}")
    return win_s

if run_seed:
    seed_ssa = os.path.join(tmp_dir, "seed.ssa")
    seed_win_s = os.path.join(tmp_dir, "seed.win.s")
    seed_winseh_s = os.path.join(tmp_dir, "seed.winseh.s")
    seed_winseh_obj = os.path.join(tmp_dir, "seed.winseh.obj")
    with gzip.open(os.path.join(root_dir, "bootstrap", "pionc-seed.ssa.gz"), "rb") as fin, \
            open(seed_ssa, "wb") as fout:
        shutil.copyfileobj(fin, fout)

jobs = min(os.cpu_count() or 1, 4)
with ThreadPoolExecutor(max_workers=jobs) as pool:
    f_seh = pool.submit(run_cmd, [qbe, "--seh", "-t", "amd64_win", "-o", seed_winseh_s, seed_ssa], "qbe --seh seed") if run_seed else None
    f_def = pool.submit(run_cmd, [qbe, "-t", "amd64_win", "-o", seed_win_s, seed_ssa], "qbe seed") if run_seed else None
    f_benches = [pool.submit(run_bench, b) for b in ("nbody", "spectralnorm", "mandelbrot_mt")]
    bench_s = [f.result() for f in f_benches]
    f_clang = None
    if run_seed:
        f_seh.result()
        if clang_bin:
            f_clang = pool.submit(
                run_cmd,
                [clang_bin, "-target", "x86_64-pc-windows-msvc", "-c", seed_winseh_s, "-o", seed_winseh_obj],
                "clang assemble seed.winseh.s",
            )
    for ws in bench_s:
        check_frames.run_args([ws, os.devnull])
    if run_seed:
        check_frames.run_args([seed_winseh_s, os.devnull, "--seh"])
        f_def.result()
        check_frames.run_args([seed_win_s, os.devnull])
        if f_clang is not None:
            f_clang.result()
PYEOF
# pionc passes --seh exactly for MSVC builds (PION_WIN_ABI=msvc)
printf 'pub fn main(world : World) -> Int {\n  io_println(world, "seh")\n  0\n}\n' > "$TMP_DIR/seh_main.pion"
PION_WIN_ABI=msvc "$PIONC" build --target amd64_win --emit-asm "$TMP_DIR/msvc.s" "$TMP_DIR/seh_main.pion"
PION_WIN_ABI=mingw "$PIONC" build --target amd64_win --emit-asm "$TMP_DIR/mingw.s" "$TMP_DIR/seh_main.pion"
grep -q '^[[:space:]]*\.seh_proc ' "$TMP_DIR/msvc.s" || fail "pionc PION_WIN_ABI=msvc did not pass --seh"
if grep -q '\.seh_' "$TMP_DIR/mingw.s"; then fail "pionc PION_WIN_ABI=mingw emitted .seh_*"; fi
python3 -E "$DIR/check_frames.py" "$TMP_DIR/msvc.s" /dev/null --seh
python3 -E "$DIR/check_frames.py" "$TMP_DIR/mingw.s" /dev/null
# 6. Repeated ABI queries in each build reuse the driver's answer. The
# next process must probe again even with the same driver path and CAS.
# Use a host executable because native Windows cannot launch a shell script.
DM="$TMP_DIR/dumpmachine"
DM_NAT="${TMP_NAT}${NAT_SEP}dumpmachine"
DM_CC=cc
case "$HOST_S" in MINGW*|MSYS*|CYGWIN*) DM_CC=cc.exe ;; esac
mkdir -p "$DM/pkg"
cat > "$DM/cc.c" <<'CCEOF'
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

int main(int argc, char **argv) {
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "-dumpmachine") == 0) {
            const char *path = getenv("P120_DM_LOG");
            const char *triple = getenv("P120_DM_TRIPLE");
            if (!path || !triple) return 1;
            FILE *log = fopen(path, "ab");
            if (!log || fputs("probe\n", log) == EOF || fclose(log)) return 1;
            puts(triple);
            return 0;
        }
        if (strcmp(argv[i], "--version") == 0) {
            puts("fake-cc 1.0");
            return 0;
        }
    }
    fputs("unexpected args\n", stderr);
    return 1;
}
CCEOF
"$CC_BIN" -std=c99 "$DM/cc.c" -o "$DM/$DM_CC"
printf 'pub fn main(world : World) -> Int {\n  io_println(world, p120_dm_msg())\n  0\n}\n' > "$DM/pkg/main.pion"
printf 'fn p120_dm_msg() -> String {\n  "dm"\n}\n' > "$DM/pkg/msg.pion"
dm_run() { # <want calls> <triple> <label> <emit flag> <output name> <native input>
  want=$1 label=$3
  rm -f "$DM/calls"
  CC="${DM_NAT}${NAT_SEP}$DM_CC" P120_DM_LOG="${DM_NAT}${NAT_SEP}calls" P120_DM_TRIPLE="$2" \
    PION_NO_DIRECT_OBJ=0 PION_CACHE_DIR="${TMP_NAT}${NAT_SEP}cas" \
    "$PIONC" build --target amd64_win "$4" "${DM_NAT}${NAT_SEP}$5" "$6" > "$DM/out.log" 2>&1 \
    || { cat "$DM/out.log" >&2; fail "dumpmachine: $label build failed"; }
  got=0
  [ ! -f "$DM/calls" ] || got=$(wc -l < "$DM/calls" | tr -d ' ')
  [ "$got" -eq "$want" ] || fail "dumpmachine: $label ran -dumpmachine $got times, want $want"
}
dm_seh() { grep -q '^[[:space:]]*\.seh_proc ' "$1" || fail "dumpmachine: $2 has no .seh_proc"; }
dm_noseh() {
  [ -s "$1" ] || fail "dumpmachine: $2 missing assembly"
  if grep -q '\.seh_' "$1"; then fail "dumpmachine: $2 has .seh_*"; fi
}
(
  unset PION_WIN_ABI
  msvc=x86_64-pc-windows-msvc
  gnu=x86_64-w64-windows-gnu
  single="${TMP_NAT}${NAT_SEP}seh_main.pion"
  pkg="${DM_NAT}${NAT_SEP}pkg"
  dm_run 1 "$msvc" "msvc --emit-asm" --emit-asm m1.s "$single"
  dm_seh "$DM/m1.s" "msvc --emit-asm"
  dm_run 1 "$msvc" "msvc --emit-obj" --emit-obj m1.o "$single"
  python3 -E "$DIR/check_unwind.py" --coff "$DM/m1.s" "$DM/m1.o" || fail "dumpmachine: msvc --emit-obj unwind tables"
  dm_run 1 "$msvc" "msvc multi-file --emit-asm" --emit-asm pkg.s "$pkg"
  dm_seh "$DM/pkg.s" "msvc multi-file --emit-asm"
  dm_run 1 "$gnu" "gnu --emit-asm, same CC and CAS" --emit-asm g1.s "$single"
  dm_noseh "$DM/g1.s" "gnu --emit-asm"
  dm_run 1 "$gnu" "gnu --emit-obj, same CC and CAS" --emit-obj g1.o "$single"
  python3 -E "$DIR/check_unwind.py" --no-unwind "$DM/g1.o" || fail "dumpmachine: gnu --emit-obj has unwind data"
  dm_run 1 "$gnu" "gnu multi-file --emit-asm" --emit-asm pkg_g.s "$pkg"
  dm_noseh "$DM/pkg_g.s" "gnu multi-file --emit-asm"
  dm_run 1 "$msvc" "msvc again, same CC and CAS" --emit-asm m2.s "$single"
  cmp -s "$DM/m1.s" "$DM/m2.s" || fail "dumpmachine: msvc --emit-asm differs after a gnu run"
  PION_WIN_ABI=msvc dm_run 0 "$gnu" "PION_WIN_ABI=msvc" --emit-asm e1.s "$pkg"
  dm_seh "$DM/e1.s" "PION_WIN_ABI=msvc"
  PION_WIN_ABI=mingw dm_run 0 "$msvc" "PION_WIN_ABI=mingw" --emit-asm e2.s "$pkg"
  dm_noseh "$DM/e2.s" "PION_WIN_ABI=mingw"
)
"$QBE" -t amd64_sysv -o "$TMP_DIR/sysv.s" "$F/fixture.ssa"
if grep -q 'movups' "$TMP_DIR/sysv.s"; then fail "amd64_sysv text has movups"; fi
awk '/^p120_vol:/,/end function/' "$TMP_DIR/win.s" > "$TMP_DIR/vol_only.s"
python3 -E "$DIR/check_frames.py" "$TMP_DIR/vol_only.s" --all-nosave
# Mixed alloc4 + alloc8 (without alloc16) and alloc4 + alloc8 + alloc16 across
# all QBE targets: slot area must be padded to the max alloc alignment so both
# bottom-up (amd64_win) and top-down (amd64_sysv/apple rbp, arm64, rv64) keep
# every alloc aligned.
cp "$DIR/mix_alloc.ssa" "$TMP_DIR/mix_alloc.ssa"
cp "$DIR/mix_drv.c" "$TMP_DIR/mix_drv.c"
for TGT in amd64_sysv amd64_apple amd64_win arm64 arm64_apple rv64; do
  "$QBE" -t "$TGT" -o "$TMP_DIR/mix_$TGT.s" "$TMP_DIR/mix_alloc.ssa"
done
python3 -E - "$TMP_DIR" <<'PYEOF' || fail "cross-target mixed alloc4+alloc8 alignment"
import pathlib, re, sys
d = pathlib.Path(sys.argv[1])
def fn_lines(path, name):
    lines = path.read_text().splitlines()
    out, on = [], False
    for ln in lines:
        if re.match(rf'^_?{name}:$', ln.strip()):
            on = True; continue
        if on:
            if re.match(r'^(\.size|/\* end function|export|function|_?mix)', ln.strip()):
                break
            out.append(ln)
    assert out, f"missing {name} in {path}"
    return out

def find_off(tgt, txt, reg):
    if tgt.startswith('amd64'):
        fp = 'rsp' if tgt == 'amd64_win' else 'rbp'
        m = re.search(rf'(?:leaq\s+(-?\d*)\(%{fp}\),\s*%{reg}|movq\s+%{fp},\s*%{reg})\b', txt)
        if not m:
            return None
        return int(m.group(1)) if m.group(1) else 0
    if tgt.startswith('arm64'):
        m = re.search(rf'add\s+{reg},\s*x29,\s*#(\d+)\b', txt)
        if m:
            return int(m.group(1))
        if re.search(rf'mov\s+{reg},\s*x29\b', txt):
            return 0
        return None
    if tgt == 'rv64':
        m = re.search(rf'addi?\s+{reg},\s*fp,\s*(-?\d+)\b', txt)
        if m:
            return int(m.group(1))
        if re.search(rf'mv\s+{reg},\s*fp\b', txt):
            return 0
        return None
    return None

# Check mix48_call's 2nd argument (%b8, alloc8 8) offset is 0 mod 8 on every target
for tgt, reg in [
    ('amd64_sysv', 'rsi'), ('amd64_apple', 'rsi'), ('amd64_win', 'rdx'),
    ('arm64', 'x1'), ('arm64_apple', 'x1'), ('rv64', 'a1'),
]:
    txt = '\n'.join(fn_lines(d / f'mix_{tgt}.s', 'mix48_call'))
    off = find_off(tgt, txt, reg)
    if off is None:
        print(f"FAIL: {tgt} mix48_call missing expected %b8 addr:\n{txt}", file=sys.stderr)
        raise SystemExit(1)
    if off % 8 != 0:
        print(f"FAIL: {tgt} mix48_call alloc8 offset {off} not 8-byte aligned", file=sys.stderr)
        raise SystemExit(1)

# Check mix4816_call's 3rd argument (%c16, alloc16 16) is 0 mod 16 and 2nd (%b8) is 0 mod 8
for tgt, r8, r16 in [
    ('amd64_sysv', 'rsi', 'rdx'), ('amd64_apple', 'rsi', 'rdx'), ('amd64_win', 'rdx', 'r8'),
    ('arm64', 'x1', 'x2'), ('arm64_apple', 'x1', 'x2'), ('rv64', 'a1', 'a2'),
]:
    txt = '\n'.join(fn_lines(d / f'mix_{tgt}.s', 'mix4816_call'))
    o8, o16 = find_off(tgt, txt, r8), find_off(tgt, txt, r16)
    if o8 is None or o16 is None:
        print(f"FAIL: {tgt} mix4816_call missing expected addr:\n{txt}", file=sys.stderr)
        raise SystemExit(1)
    if o8 % 8 != 0 or o16 % 16 != 0:
        print(f"FAIL: {tgt} mix4816_call misaligned: b8={o8} c16={o16}", file=sys.stderr)
        raise SystemExit(1)
PYEOF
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
if [ "$SKIP_SEED" = 1 ]; then
  echo "p120 benchmarks (seed skipped on Windows PE): amd64_win frames OK; amd64_sysv without xmm saves; xmm0..xmm5-only code saves nothing; mixed alloc4+alloc8(+alloc16) aligned across all 6 targets"
else
  echo "p120 benchmarks + seed: amd64_win frames OK; amd64_sysv without xmm saves; xmm0..xmm5-only code saves nothing; mixed alloc4+alloc8(+alloc16) aligned across all 6 targets"
fi

# 4. ASan + UBSan QBE.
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
if [ -n "$SAN_QBE" ]; then
  export ASAN_OPTIONS="detect_leaks=0:halt_on_error=1:detect_stack_use_after_return=0:fast_unwind_on_malloc=0:quarantine_size_mb=16"
  export UBSAN_OPTIONS="halt_on_error=1:print_stacktrace=1"
  python3 -E - "$QBE" "$SAN_QBE" "$TMP_DIR" \
    "$F/fixture.ssa" "$TMP_DIR/nbody.ssa" "$TMP_DIR/spectralnorm.ssa" "$TMP_DIR/mandelbrot_mt.ssa" <<'PYEOF'
import os, subprocess, sys
from concurrent.futures import ThreadPoolExecutor

qbe, san_qbe, tmp_dir = sys.argv[1:4]
inputs = sys.argv[4:]
routes = [
    ["-t", "amd64_win"],
    ["--seh", "-t", "amd64_win"],
    ["-t", "amd64_win", "--obj"],
    ["--seh", "-t", "amd64_win", "--obj"],
    ["-t", "amd64_sysv"],
    ["-t", "amd64_sysv", "--obj"],
    ["-t", "arm64"],
    ["-t", "arm64_apple"],
]
tasks = []
idx = 0
for inp in inputs:
    for opts in routes:
        tasks.append((idx, inp, opts))
        idx += 1
assert len(tasks) == 32, f"expected 32 replay tasks, got {len(tasks)}"
jobs = min(os.cpu_count() or 1, 4)

def run_one(item):
    i, inp, opts = item
    ref_out = os.path.join(tmp_dir, f"ref_{i}.out")
    san_out = os.path.join(tmp_dir, f"san_{i}.out")
    r1 = subprocess.run([qbe, *opts, "-o", ref_out, inp])
    if r1.returncode != 0:
        raise SystemExit(f"FAIL: p120 out/qbe {' '.join(opts)} {inp}")
    r2 = subprocess.run([san_qbe, *opts, "-o", san_out, inp], capture_output=True, text=True)
    if r2.returncode != 0:
        sys.stderr.write(r2.stderr)
        raise SystemExit(f"FAIL: p120 sanitized QBE {' '.join(opts)} {inp}")
    if r2.stderr:
        sys.stderr.write(r2.stderr)
        raise SystemExit(f"FAIL: p120 sanitized QBE {' '.join(opts)} {inp} wrote diagnostics")
    with open(ref_out, "rb") as f1, open(san_out, "rb") as f2:
        if f1.read() != f2.read():
            raise SystemExit(f"FAIL: p120 sanitized QBE {' '.join(opts)} {inp}: output differs from out/qbe")

with ThreadPoolExecutor(max_workers=jobs) as pool:
    list(pool.map(run_one, tasks))
PYEOF
  echo "p120 ASan+UBSan QBE: 32 outputs (4 inputs x amd64_win text/--seh/--obj/--seh+--obj / amd64_sysv text+--obj / arm64 / arm64_apple) clean and equal to out/qbe"
elif [ "${PION_REQUIRE_SANITIZERS:-0}" = 1 ]; then
  fail "needs ASan+UBSan (PION_REQUIRE_SANITIZERS=1) but $CC_BIN cannot build one"
else
  echo "NOTE: $CC_BIN -fsanitize=address,undefined unavailable; skipping the sanitized QBE replay"
fi

# 5. Regression: rega sethint must ignore avoided caller-saved registers in hint.m
# (no callee<->caller ping-pong across sequential calls on amd64_win/amd64_sysv/arm64_apple)
# and amd64_win prologues must not emit unused CET endbr64.
cat > "$TMP_DIR/rega_hint.ssa" <<'EOF'
export function $p120_seq_calls(l %p) {
@start
	%a0 =l add %p, 8
	%v0 =l loadl %a0
	call $p120_sink(l %v0)
	%a1 =l add %p, 16
	%v1 =l loadl %a1
	call $p120_sink(l %v1)
	%a2 =l add %p, 24
	%v2 =l loadl %a2
	call $p120_sink(l %v2)
	ret
}
EOF
python3 -E - "$QBE" "$TMP_DIR/rega_hint.ssa" <<'PYEOF' || fail "rega hint / win64 endbr64 regression"
import re, subprocess, sys

qbe, ssa = sys.argv[1], sys.argv[2]
for tgt, extra in [("amd64_win", []), ("amd64_win", ["--seh"]), ("amd64_sysv", []), ("arm64_apple", [])]:
    out = subprocess.check_output([qbe, *extra, "-t", tgt, ssa], text=True)
    lines = [l.strip() for l in out.splitlines() if l.strip()]
    if tgt == "amd64_win" and any(l == "endbr64" for l in lines):
        raise SystemExit(f"unexpected endbr64 in {tgt} {extra}")
    # No back-to-back reg<->reg ping-pong copies (movq %a, %b; movq %b, %a or mov xA, xB; mov xB, xA).
    for a, b in zip(lines, lines[1:]):
        m1 = re.match(r'^(movq|mov)\s+([^,\s]+),\s*([^,\s]+)$', a)
        m2 = re.match(r'^(movq|mov)\s+([^,\s]+),\s*([^,\s]+)$', b)
        if m1 and m2 and m1.group(1) == m2.group(1) and m1.group(2) == m2.group(3) and m1.group(3) == m2.group(2):
            raise SystemExit(f"ping-pong move in {tgt} {extra}: {a} / {b}")
    # Exactly 1 reg-to-reg copy of the parameter into a callee-saved register (not 4).
    if tgt.startswith("amd64"):
        movs = [l for l in lines if re.match(r'^movq\s+%\w+,\s*%\w+$', l) and "%rsp" not in l and "%rbp" not in l]
    else:
        movs = [l for l in lines if re.match(r'^mov\s+x\d+,\s*x\d+$', l)]
    if len(movs) != 1:
        raise SystemExit(f"expected 1 param save move in {tgt} {extra}, got {len(movs)}: {movs}")
PYEOF
echo "p120 OK"
