#!/bin/sh
# P163: post-allocation Jjmp tail merging (vendor/qbe/spill.c merge_jmp_tails)
# and ARM64 tbz / tbnz for one-bit tests (vendor/qbe/arm64/emit.c
# arm64_tbz_ins, arm64_tbz_plan; text asm and --obj agree byte for byte).
# 1. text asm of arm64 / arm64_apple / amd64_sysv: the four arms of tmsel
#    keep their common two calls once (and more of their tails where the
#    arms differ only before their first call), tmret its common release once, and
#    tmloop (the same arms inside a loop) keeps every copy;
# 2. text asm of arm64 / arm64_apple / arm64_win: a branch on bit 0, 1, 31
#    (w) or 32, 63 (l) of a register is one tbz / tbnz naming that bit, a
#    test of two bits stays tst + b.cond; in far.ssa (a function past the
#    32 KiB bound of tbz, generated here) the near bit test takes tbz and
#    the one whose target lies more than 32 KiB away stays tst + b.cond
#    (Windows: no tbz past the bound);
# 3. on the host, text asm and --obj both run the fixtures to the C answers,
#    tmnest among them: a block a deeper tail merge already cut never joins
#    a shallower group (all five targets compile it);
# 4. the direct object encoder and the system assembler agree on the raw
#    bytes of every text section and on every relocation: x86_64 ELF on
#    Linux, arm64 Mach-O and arm64 ELF on Darwin (tm.ssa and far.ssa).
set -eu

QBE="${PION_QBE:-${1:-}}"
HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT_DIR=$(CDPATH= cd -- "$HERE/../../.." && pwd)
[ -n "$QBE" ] || QBE="$ROOT_DIR/out/qbe"
CC="${CC:-cc}"
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

# far.ssa: tbfar(x, y) bumps 1 or 2 on bit 2 of x (a near test), then on
# bit 1 of x runs one of two chains of N (a = (a + y) ^ k) steps (each some
# 36 KiB: whichever comes first, the other is out of tbz's reach) and
# returns a; the driver checks it against the same chain in C.
N=3000
awk -v n="$N" 'BEGIN {
  print "export function l $tbfar(w %x, l %y) {"
  print "@start"
  print "\t%b =w and %x, 4"
  print "\tjnz %b, @n1, @n2"
  print "@n1"
  print "\tcall $bump(l 1)"
  print "\tjmp @m"
  print "@n2"
  print "\tcall $bump(l 2)"
  print "\tjmp @m"
  print "@m"
  print "\t%a =w and %x, 2"
  print "\tjnz %a, @A, @B"
  print "@A"
  print "\t%a0 =l copy %y"
  for (i = 1; i <= n; i++)
    printf "\t%%s%d =l add %%a%d, %%y\n\t%%a%d =l xor %%s%d, %d\n", i, i - 1, i, i, i
  printf "\tret %%a%d\n", n
  print "@B"
  print "\t%b0 =l copy %y"
  for (i = 1; i <= n; i++)
    printf "\t%%t%d =l add %%b%d, %%y\n\t%%b%d =l xor %%t%d, %d\n", i, i - 1, i, i, 2 * i + 1
  printf "\tret %%b%d\n", n
  print "}"
}' > "$TMP_DIR/far.ssa"
EXPECT="tmsel=430001,489583,608747,668329 tmloop=-9110133039589582925 tmret=1,2,3,4 rel=10
tmnest=31806,2802369,93,121179
tb0=10,20 tb1=40,30 tb31=50,60 tb32=70,80 tb63=99,90 tb2bits=1,1,2
tbfar=1,1,1,1 acc=61536"

fn_lines() { # $1 asm, $2 function
  awk -v f="$2" '
    $0 ~ "^_?" f ":" { on = 1; next }
    on && /^_?[A-Za-z_][A-Za-z0-9_]*:/ && !/^L[a-z]*[0-9]+:/ { on = 0 }
    on && /end function/ { on = 0 }
    on { print }' "$1"
}
count() { # $1 asm, $2 function, $3 ERE
  fn_lines "$1" "$2" | grep -cE "$3" || true
}

for t in arm64 arm64_apple amd64_sysv arm64_win amd64_win; do
  "$QBE" -t "$t" -o "$TMP_DIR/tm_$t.s" "$HERE/tm.ssa"
  "$QBE" -t "$t" -o "$TMP_DIR/far_$t.s" "$TMP_DIR/far.ssa"
done

for t in arm64 arm64_apple amd64_sysv; do
  case "$t" in
    amd64*) call='^[[:space:]]*(callq?|jmp)[[:space:]]+_?' ;;
    *)      call='^[[:space:]]*(bl|b)[[:space:]]+_?' ;;
  esac
  n=$(count "$TMP_DIR/tm_$t.s" tmsel "${call}bump\b")
  [ "$n" -le 7 ] || { fn_lines "$TMP_DIR/tm_$t.s" tmsel >&2; fail "$t: tmsel has $n calls of bump (at most 7: 4 arms + 2 shared + join; 13 unmerged)"; }
  n=$(count "$TMP_DIR/tm_$t.s" tmloop "${call}bump\b")
  [ "$n" -eq 7 ] || { fn_lines "$TMP_DIR/tm_$t.s" tmloop >&2; fail "$t: tmloop has $n calls of bump (want 7: loop arms stay apart)"; }
  n=$(count "$TMP_DIR/tm_$t.s" tmret "${call}release\b")
  [ "$n" -eq 1 ] || { fn_lines "$TMP_DIR/tm_$t.s" tmret >&2; fail "$t: tmret has $n calls of release (want 1)"; }
done
echo "[PASS] arm64 / arm64_apple / amd64_sysv text asm: common tails kept once, loop arms apart"

tbz='^[[:space:]]*tbn?z[[:space:]]'
for t in arm64 arm64_apple arm64_win; do
  for fb in tb0:0 tb1:1 tb31:31 tb32:32 tb63:63; do
    f=${fb%%:*}; bit=${fb#*:}
    case "$bit" in 3[2-9]|[4-6][0-9]) reg=x ;; *) reg=w ;; esac
    body=$(fn_lines "$TMP_DIR/tm_$t.s" "$f")
    echo "$body" | grep -qE "^[[:space:]]*tbn?z[[:space:]]+${reg}[0-9]+, #${bit}, " \
      || { echo "$body" >&2; fail "$t: $f has no tbz/tbnz ${reg}N, #$bit"; }
    if echo "$body" | grep -qE '^[[:space:]]*tst[[:space:]]'; then
      echo "$body" >&2; fail "$t: $f keeps its tst"
    fi
  done
  [ "$(count "$TMP_DIR/tm_$t.s" tb2bits "$tbz")" -eq 0 ] || fail "$t: tb2bits tests two bits with tbz"
  far_tbz=$(count "$TMP_DIR/far_$t.s" tbfar "$tbz")
  far_tst=$(count "$TMP_DIR/far_$t.s" tbfar '^[[:space:]]*tst[[:space:]]+w[0-9]+, #0x2$')
  case "$t" in
    arm64_win) want_tbz=0; want_tst=1 ;;
    *)         want_tbz=1; want_tst=1 ;;
  esac
  [ "$far_tbz" -eq "$want_tbz" ] && [ "$far_tst" -eq "$want_tst" ] \
    || fail "$t: tbfar has $far_tbz tbz/tbnz and $far_tst tst #0x2 (want $want_tbz and $want_tst)"
done
echo "[PASS] arm64 / arm64_apple / arm64_win text asm: one-bit tests branch with tbz / tbnz, out of reach falls back"

run_host() { # $1 target, $2 asm|obj
  for f in tm far; do
    src="$HERE/$f.ssa"
    [ "$f" = far ] && src="$TMP_DIR/far.ssa"
    if [ "$2" = asm ]; then
      "$CC" -c "$TMP_DIR/${f}_$1.s" -o "$TMP_DIR/${f}_$1_asm.o"
    else
      "$QBE" -t "$1" --obj -o "$TMP_DIR/${f}_$1_obj.o" "$src"
    fi
  done
  "$CC" -O1 -DFAR_N="$N" "$HERE/driver.c" "$TMP_DIR/tm_$1_$2.o" "$TMP_DIR/far_$1_$2.o" -o "$TMP_DIR/run_$1_$2"
  OUT=$("$TMP_DIR/run_$1_$2")
  [ "$OUT" = "$EXPECT" ] || fail "$1 $2 execution:
$OUT
(expected)
$EXPECT"
  echo "[PASS] $1 $2 execution"
}

same() { # $1 label, $2 a, $3 b
  if ! cmp -s "$2" "$3"; then
    diff "$2" "$3" | head -40 >&2
    fail "$1: --obj differs from the assembler's object"
  fi
}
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
macho_dump() { # $1 object, $2 out
  otool -t "$1" | tail -n +2 > "$2"
  otool -rv "$1" | tail -n +3 | sort >> "$2"
}

case "$(uname -s):$(uname -m)" in
  Linux:x86_64|Linux:amd64)
    run_host amd64_sysv asm
    run_host amd64_sysv obj
    if command -v objdump >/dev/null 2>&1; then
      for f in tm far; do
        elf_dump "$TMP_DIR/${f}_amd64_sysv_asm.o" "$TMP_DIR/${f}_asm.dump"
        elf_dump "$TMP_DIR/${f}_amd64_sysv_obj.o" "$TMP_DIR/${f}_obj.dump"
        same "x86_64 ELF $f.ssa" "$TMP_DIR/${f}_asm.dump" "$TMP_DIR/${f}_obj.dump"
      done
      echo "[PASS] x86_64 ELF: --obj == assembler (text bytes + relocations)"
    fi
    ;;
  Darwin:arm64)
    run_host arm64_apple asm
    run_host arm64_apple obj
    for f in tm far; do
      macho_dump "$TMP_DIR/${f}_arm64_apple_asm.o" "$TMP_DIR/${f}_asm.dump"
      macho_dump "$TMP_DIR/${f}_arm64_apple_obj.o" "$TMP_DIR/${f}_obj.dump"
      same "arm64 Mach-O $f.ssa" "$TMP_DIR/${f}_asm.dump" "$TMP_DIR/${f}_obj.dump"
    done
    echo "[PASS] arm64 Mach-O: --obj == assembler (text bytes + relocations)"
    if command -v objdump >/dev/null 2>&1 \
       && "$CC" --target=aarch64-linux-gnu -c "$TMP_DIR/tm_arm64.s" -o "$TMP_DIR/etm_asm.o" 2>/dev/null; then
      "$CC" --target=aarch64-linux-gnu -c "$TMP_DIR/far_arm64.s" -o "$TMP_DIR/efar_asm.o"
      "$QBE" -t arm64 --obj -o "$TMP_DIR/etm_obj.o" "$HERE/tm.ssa"
      "$QBE" -t arm64 --obj -o "$TMP_DIR/efar_obj.o" "$TMP_DIR/far.ssa"
      for f in etm efar; do
        elf_dump "$TMP_DIR/${f}_asm.o" "$TMP_DIR/${f}_asm.dump"
        elf_dump "$TMP_DIR/${f}_obj.o" "$TMP_DIR/${f}_obj.dump"
        same "arm64 ELF $f" "$TMP_DIR/${f}_asm.dump" "$TMP_DIR/${f}_obj.dump"
      done
      echo "[PASS] arm64 ELF: --obj == assembler (text bytes + relocations)"
    fi
    ;;
  Linux:aarch64|Linux:arm64)
    run_host arm64 asm
    run_host arm64 obj
    ;;
  *)
    echo "[SKIP] P163 execution: no host target"
    ;;
esac
echo "P163 Jjmp tail merging + ARM64 tbz / tbnz: OK"
