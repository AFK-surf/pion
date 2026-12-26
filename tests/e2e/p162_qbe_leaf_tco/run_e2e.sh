#!/bin/sh
# P162: frame-free functions and direct tail calls (vendor/qbe qbe_tailplan,
# arm64_frameless, amd64_sysv_rbp; text asm and --obj agree byte for byte).
# 1. text asm of arm64 / arm64_apple / amd64_sysv: leaves and functions whose
#    every call is a tail call carry no frame (no x29/x30 save, no %rbp), a
#    final direct call that returns its result leaves as `b sym` / `jmp sym`
#    after the epilogue, and the fail-closed cases (address of a stack slot,
#    stack arguments, a result changed after the call, variadic) keep
#    `bl`/`call` + `ret`; gate.ssa holds the return-register gate (returns
#    that disagree, a void call ending a value-returning function, pairs,
#    sret) and indirect calls, dynamic allocation, incoming stack arguments
#    and a jtbl sharing the return block (jtdyn.ssa); Windows (arm64_win, amd64_win) is
#    unchanged;
# 2. on the host, text asm and --obj both run the fixture (10M-deep tail
#    recursion and 6M-deep mutual tail recursion included) to the C answers;
# 3. the direct object encoder and the system assembler agree on the raw
#    bytes of every text section and on every relocation (offset, type,
#    symbol, addend): x86_64 ELF on Linux, arm64 Mach-O and arm64 ELF on
#    Darwin (tco.ssa and gate.ssa; jtdyn.ssa says why it is left out); the
#    self tail call jumps to its own function in both.
set -eu

QBE="${PION_QBE:-${1:-}}"
HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT_DIR=$(CDPATH= cd -- "$HERE/../../.." && pwd)
[ -n "$QBE" ] || QBE="$ROOT_DIR/out/qbe"
CC="${CC:-cc}"
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
EXPECT="leafadd=42 unit=42 fwd=40 viaend=17,100 saved=71 fl=7.5 countdown=50000005000000 ping=6000004 esc=42 stk=385 trunc=41 mism=1 va=17
vfwd=5 instk=28 jt=1008 mixret=16,7 nv=3 pfwd=10,11 p1=13,4 big=5,10,15 ind=101 dyn=7"
FRAMELESS="leafadd unit fwd viaend fl countdown ping pong vfwd jt"
TAIL="unit fwd viaend saved fl countdown ping pong vfwd instk jt"
KEEP="esc stk trunc1 mism va mixret nv pfwd p1 bigfwd ind dyn"
CALLEES="g|h|sink|bump|fd|rd|mkpair|mkbig|countdown|ping|pong"

fn_lines() { # $1 asm, $2 function
  awk -v f="$2" '
    $0 ~ "^_?" f ":" { on = 1; next }
    on && /^_?[A-Za-z_][A-Za-z0-9_]*:/ && !/^L[a-z]*[0-9]+:/ { on = 0 }
    on && /end function/ { on = 0 }
    on { print }' "$1"
}
fail() { echo "FAIL: $*" >&2; exit 1; }

check_shapes() { # $1 asm, $2 target
  case "$2" in
    amd64*) frame='%rbp'; tailre="^[[:space:]]*jmp[[:space:]]+_?($CALLEES)(@plt)?\$"
            callre='^[[:space:]]*callq?[[:space:]]'; retre='^[[:space:]]*retq?$' ;;
    *)      frame='x29|x30'; tailre="^[[:space:]]*b[[:space:]]+_?($CALLEES)\$"
            callre='^[[:space:]]*blr?[[:space:]]'; retre='^[[:space:]]*ret$' ;;
  esac
  for f in $FRAMELESS; do
    if fn_lines "$1" "$f" | grep -qE "$frame"; then
      fn_lines "$1" "$f" >&2; fail "$2: $f must not set up a frame"
    fi
  done
  for f in $TAIL; do
    body=$(fn_lines "$1" "$f")
    echo "$body" | grep -qE "$tailre" || { echo "$body" >&2; fail "$2: $f has no tail jump"; }
    # saved keeps its two inner calls; the others keep none.
    if [ "$f" != saved ] && echo "$body" | grep -qE "$callre"; then
      echo "$body" >&2; fail "$2: $f keeps a call it must not"
    fi
  done
  for f in $KEEP; do
    body=$(fn_lines "$1" "$f")
    echo "$body" | grep -qE "$callre" && echo "$body" | grep -qE "$retre" \
      || { echo "$body" >&2; fail "$2: $f must keep call + ret"; }
    if echo "$body" | grep -qE "$tailre"; then
      echo "$body" >&2; fail "$2: $f must not tail-jump"
    fi
  done
  # The empty return block only tail calls reach is not emitted.
  [ "$(fn_lines "$1" viaend | grep -cE "$retre")" -eq 0 ] || fail "$2: viaend keeps a dead ret"
  # ... but one a jtbl also reaches stays.
  [ "$(fn_lines "$1" jt | grep -cE "$retre")" -eq 1 ] || fail "$2: jt lost the return its jtbl reaches"
  echo "[PASS] $2 text asm: frame-free + tail-call shapes"
}

# self.ssa holds the self tail call: assemblers bind a branch to a global of
# its own section without a relocation (--obj keeps one), so the object
# comparison of step 3 covers tco.ssa alone.
for t in arm64 arm64_apple amd64_sysv; do
  "$QBE" -t "$t" -o "$TMP_DIR/tco_$t.s" "$HERE/tco.ssa"
  "$QBE" -t "$t" -o "$TMP_DIR/self_$t.s" "$HERE/self.ssa"
  "$QBE" -t "$t" -o "$TMP_DIR/gate_$t.s" "$HERE/gate.ssa"
  "$QBE" -t "$t" -o "$TMP_DIR/jtdyn_$t.s" "$HERE/jtdyn.ssa"
  cat "$TMP_DIR/self_$t.s" "$TMP_DIR/tco_$t.s" "$TMP_DIR/gate_$t.s" "$TMP_DIR/jtdyn_$t.s" > "$TMP_DIR/all_$t.s"
  check_shapes "$TMP_DIR/all_$t.s" "$t"
done
# Windows keeps every frame and call (.pdata/.xdata unwind codes).
for t in arm64_win amd64_win; do
  "$QBE" -t "$t" -o "$TMP_DIR/tco_$t.s" "$HERE/tco.ssa"
  "$QBE" -t "$t" -o "$TMP_DIR/gate_$t.s" "$HERE/gate.ssa"
  "$QBE" -t "$t" -o "$TMP_DIR/jtdyn_$t.s" "$HERE/jtdyn.ssa"
  if cat "$TMP_DIR/tco_$t.s" "$TMP_DIR/gate_$t.s" "$TMP_DIR/jtdyn_$t.s" | grep -qE "^[[:space:]]*(b|jmp)[[:space:]]+($CALLEES)\$"; then
    fail "$t: tail jump on Windows"
  fi
done
echo "[PASS] arm64_win / amd64_win: no tail jumps"

run_host() { # $1 target, $2 asm|obj
  for f in tco self gate jtdyn; do
    if [ "$2" = asm ]; then
      "$CC" -c "$TMP_DIR/${f}_$1.s" -o "$TMP_DIR/${f}_$1_asm.o"
    else
      "$QBE" -t "$1" --obj -o "$TMP_DIR/${f}_$1_obj.o" "$HERE/$f.ssa"
    fi
  done
  "$CC" -O1 "$HERE/driver.c" "$TMP_DIR/tco_$1_$2.o" "$TMP_DIR/self_$1_$2.o" \
    "$TMP_DIR/gate_$1_$2.o" "$TMP_DIR/jtdyn_$1_$2.o" -o "$TMP_DIR/run_$1_$2"
  OUT=$("$TMP_DIR/run_$1_$2")
  [ "$OUT" = "$EXPECT" ] || fail "$1 $2 execution: $OUT (expected $EXPECT)"
  echo "[PASS] $1 $2 execution"
}

same() { # $1 label, $2 a, $3 b
  if ! cmp -s "$2" "$3"; then
    diff "$2" "$3" | head -40 >&2
    fail "$1: --obj differs from the assembler's object"
  fi
}

# ELF (objdump of binutils or LLVM): the raw bytes of every text section and
# every relocation as section, offset, type and symbol+addend (symbol indices
# differ; LLVM's objdump ignores -j with -r, so all are read at once).
elf_dump() { # $1 object, $2 out
  : > "$2"
  for sec in $(objdump -h "$1" | awk '$2 ~ /^\.text/ { print $2 }'); do
    echo "== $sec" >> "$2"
    objdump -s -j "$sec" "$1" | awk '/^ [0-9a-f]+ / { print $1, $2, $3, $4, $5 }' >> "$2"
  done
  grep -qv '^== ' "$2" || fail "$1: no text bytes"
  objdump -r "$1" | awk '
    /^RELOCATION RECORDS FOR/ { sec = $4; next }
    /^[0-9a-f]+ / { print sec, $1, $2, $3 }' | sort >> "$2"
}

# Mach-O: the raw bytes of __text and every relocation, all fields.
macho_dump() { # $1 object, $2 out
  otool -t "$1" | tail -n +2 > "$2"
  otool -rv "$1" | tail -n +3 | sort >> "$2"
}

# The self tail call: the encoder leaves a relocation naming countdown; the
# assembler either does too (ELF with a section per function) or binds the
# branch to countdown's own address.
self_target() { # $1 asm object, $2 --obj object, $3 relocation type
  objdump -r "$2" | grep -qE "$3[[:space:]]+_?countdown" \
    || { objdump -r "$2" >&2; fail "$2: the self tail call has no $3 to countdown"; }
  objdump -r "$1" | grep -qE "$3[[:space:]]+_?countdown" && return 0
  at=$(nm "$1" | awk '$3 ~ /^_?countdown$/ { sub(/^0+/, "", $1); print ($1 == "" ? "0" : $1) }')
  [ -n "$at" ] || fail "$1: no countdown symbol"
  objdump -d "$1" | awk -v at="$at" '
    $0 ~ /[[:space:]](b|jmp)[[:space:]]+(0x)?[0-9a-f]+([[:space:]]|$)/ {
      for (i = 1; i < NF; i++) if ($i == "b" || $i == "jmp") {
        t = $(i + 1); sub(/^0x/, "", t); sub(/^0+/, "", t); if (t == "") t = "0"
        if (t == at) found = 1
      }
    }
    END { exit !found }' \
    || { objdump -d "$1" >&2; fail "$1: the self tail call does not reach countdown ($at)"; }
}

case "$(uname -s):$(uname -m)" in
  Linux:x86_64|Linux:amd64)
    run_host amd64_sysv asm
    run_host amd64_sysv obj
    if command -v objdump >/dev/null 2>&1; then
      for f in tco gate; do
        elf_dump "$TMP_DIR/${f}_amd64_sysv_asm.o" "$TMP_DIR/${f}_asm.dump"
        elf_dump "$TMP_DIR/${f}_amd64_sysv_obj.o" "$TMP_DIR/${f}_obj.dump"
        same "x86_64 ELF $f.ssa" "$TMP_DIR/${f}_asm.dump" "$TMP_DIR/${f}_obj.dump"
      done
      grep -qE 'R_X86_64_PLT32 ping-0x0*4$' "$TMP_DIR/tco_obj.dump" || fail "no PLT32 tail relocation"
      self_target "$TMP_DIR/self_amd64_sysv_asm.o" "$TMP_DIR/self_amd64_sysv_obj.o" R_X86_64_PLT32
      echo "[PASS] x86_64 ELF: --obj == assembler (text bytes + relocations), self tail call"
    fi
    ;;
  Darwin:arm64)
    run_host arm64_apple asm
    run_host arm64_apple obj
    for f in tco gate; do
      macho_dump "$TMP_DIR/${f}_arm64_apple_asm.o" "$TMP_DIR/${f}_asm.dump"
      macho_dump "$TMP_DIR/${f}_arm64_apple_obj.o" "$TMP_DIR/${f}_obj.dump"
      same "arm64 Mach-O $f.ssa" "$TMP_DIR/${f}_asm.dump" "$TMP_DIR/${f}_obj.dump"
    done
    grep -qE 'BR26[[:space:]].*[[:space:]]_ping$' "$TMP_DIR/tco_obj.dump" || fail "no BRANCH26 tail relocation"
    self_target "$TMP_DIR/self_arm64_apple_asm.o" "$TMP_DIR/self_arm64_apple_obj.o" ARM64_RELOC_BRANCH26
    echo "[PASS] arm64 Mach-O: --obj == assembler (text bytes + relocations), self tail call"
    if command -v objdump >/dev/null 2>&1 \
       && "$CC" --target=aarch64-linux-gnu -c "$TMP_DIR/tco_arm64.s" -o "$TMP_DIR/elf_asm.o" 2>/dev/null; then
      "$QBE" -t arm64 --obj -o "$TMP_DIR/elf_obj.o" "$HERE/tco.ssa"
      "$CC" --target=aarch64-linux-gnu -c "$TMP_DIR/gate_arm64.s" -o "$TMP_DIR/egate_asm.o"
      "$QBE" -t arm64 --obj -o "$TMP_DIR/egate_obj.o" "$HERE/gate.ssa"
      "$CC" --target=aarch64-linux-gnu -c "$TMP_DIR/self_arm64.s" -o "$TMP_DIR/eself_asm.o"
      "$QBE" -t arm64 --obj -o "$TMP_DIR/eself_obj.o" "$HERE/self.ssa"
      for v in asm obj; do
        elf_dump "$TMP_DIR/elf_$v.o" "$TMP_DIR/elf_$v.dump"
        elf_dump "$TMP_DIR/egate_$v.o" "$TMP_DIR/egate_$v.dump"
      done
      same "arm64 ELF tco.ssa" "$TMP_DIR/elf_asm.dump" "$TMP_DIR/elf_obj.dump"
      same "arm64 ELF gate.ssa" "$TMP_DIR/egate_asm.dump" "$TMP_DIR/egate_obj.dump"
      grep -qE 'R_AARCH64_JUMP26 ping$' "$TMP_DIR/elf_obj.dump" || fail "no JUMP26 tail relocation"
      self_target "$TMP_DIR/eself_asm.o" "$TMP_DIR/eself_obj.o" R_AARCH64_JUMP26
      echo "[PASS] arm64 ELF: --obj == assembler (text bytes + relocations), self tail call"
    fi
    ;;
  Linux:aarch64|Linux:arm64)
    run_host arm64 asm
    run_host arm64 obj
    ;;
  *)
    echo "[SKIP] P162 execution: no host target"
    ;;
esac
echo "P162 frame-free functions + direct tail calls: OK"
