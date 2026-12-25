#!/bin/sh
# P165: two x86_64 code-size cuts (vendor/qbe/amd64/emit.c and elf.c; text
# asm and --obj agree byte for byte):
#   A. the move back of the move just emitted (`movq %rA, %rB` then
#      `movq %rB, %rA`, adjacent, class l) goes, in the same block (mb,
#      mbx) or at the end of the only block falling into this one (xb.ssa,
#      a function of the compiler's own SSA, run on every path); class w
#      (mbw, movl clears bits 32-63) and an instruction in between (mbst)
#      keep it; on every amd64 target;
#   B. `movq %reg, %rdi` + a direct call of pion_rc_dec / pion_rc_inc becomes
#      a call of the runtime's stub pion_rc_{dec,inc}_<reg> (call, and jmp
#      for a tail call), except a tail call after an epilogue that pops reg
#      (rc_tailcs keeps movq %rbx, %rdi and jmp pion_rc_dec) and startup code
#      (`main`, the constant initializers: pion_init_const_rc), which runs once
#      and would only add a stub to the smallest programs; amd64_sysv and
#      amd64_win (with %rcx as the argument and no tail calls).
# 1. text asm of amd64_sysv / amd64_apple / amd64_win checks the shapes above;
# 2. on a Linux x86_64 host, text asm and --obj run the fixtures to the
#    expected trace, the caller holding a sentinel in every callee-saved
#    register (a stub entered after the epilogue popped its register records
#    5eed: bad_tailcs, the shape the backend must not emit, proves it does);
# 3. the direct object encoder and the system assembler agree on the raw
#    bytes of every text section and on every relocation (x86_64 ELF);
# 4. with a runtime archive (PION_RT_LIB), it defines exactly the 26
#    stubs the compiler may call on x86_64 ELF or COFF, and none elsewhere;
# 5. Linux x86_64: an ordinary lazy-binding shared object (`-shared
#    -Wl,-z,lazy`, no -Bsymbolic) linking the runtime calls the stubs
#    directly (no PLT slot, no dynamic export) through r10 and r12.
set -eu

QBE="${PION_QBE:-${1:-}}"
HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT_DIR=$(CDPATH= cd -- "$HERE/../../.." && pwd)
[ -n "$QBE" ] || QBE="$ROOT_DIR/out/qbe"
CC="${CC:-cc}"
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

EXPECT="mb=1235017 mbw=4007 mbst=8548 mbx=42668 glob=777
rc_bl=3000 inc:2000 dec:1000 inc:4000 dec:3000 dec:6000 inc:8000 oth:a000
bad=inc:4000 dec:5eed
xb=12374 9c5 12374 12374 inc:1234 dec:1234 inc:99 dec:51 inc:99 inc:s dec:99 dec:51 dec:0 inc:1234 dec:1234 inc:0 dec:51 dec:0 inc:1234 dec:1234"
REGS="rax rcx rdx rsi r8 r9 r10 r11 rbx r12 r13 r14 r15"

fn_lines() { # $1 asm, $2 function
  awk -v f="$2" '
    $0 ~ "^_?" f ":" { on = 1; next }
    on && /^_?[A-Za-z_][A-Za-z0-9_]*:/ && !/^\.?L[a-z]*[0-9]+:/ { on = 0 }
    on && /end function/ { on = 0 }
    on { print }' "$1"
}
count() { # $1 asm, $2 function, $3 ERE
  fn_lines "$1" "$2" | grep -cE "$3" || true
}
# adjacent `mov? %A, %B` + `mov? %B, %A` ($3: movq or movl), no label between
pairs() {
  fn_lines "$1" "$2" | awk -v m="$3" '
    /^\t/ { if ($1 == m && pa != "" && $2 == pb "," && $3 == pa) n++
            if ($1 == m && $2 ~ /^%[a-z0-9]+,$/ && $3 ~ /^%[a-z0-9]+$/) { pa = substr($2, 1, length($2) - 1); pb = $3 } else { pa = ""; pb = "" }
            next }
    { pa = ""; pb = "" }
    END { print n + 0 }'
}

for t in amd64_sysv amd64_apple amd64_win; do
  "$QBE" -t "$t" -o "$TMP_DIR/rs_$t.s" "$HERE/rs.ssa"
  "$QBE" -t "$t" -o "$TMP_DIR/xb_$t.s" "$HERE/xb.ssa"
done

stub='^[[:space:]]*(callq|jmp)[[:space:]]+_?pion_rc_(inc|dec)_(r[a-z0-9]+)(@plt)?$'
plain='^[[:space:]]*(callq|jmp)[[:space:]]+_?pion_rc_(inc|dec)(@plt)?$'
for t in amd64_sysv amd64_apple amd64_win; do
  s="$TMP_DIR/rs_$t.s"
  # 0. No dead CET endbr64 prologue on any amd64 target.
  for f in "$TMP_DIR/rs_$t.s" "$TMP_DIR/xb_$t.s"; do
    n=$(grep -cE '^[[:space:]]*endbr64($|[[:space:]])' "$f" || true)
    [ "$n" -eq 0 ] || fail "$t: unexpected $n endbr64 in $(basename "$f")"
  done
  # A. the move back
  for f in mb mbx; do
    [ "$(pairs "$s" "$f" movq)" -eq 0 ] || { fn_lines "$s" "$f" >&2; fail "$t: $f keeps a move back"; }
  done
  [ "$(pairs "$TMP_DIR/xb_$t.s" xb movq)" -eq 0 ] || { fn_lines "$TMP_DIR/xb_$t.s" xb >&2; fail "$t: xb keeps a move back"; }
  [ "$(pairs "$s" mbw movl)" -ge 1 ] || { fn_lines "$s" mbw >&2; fail "$t: mbw lost a class w move back"; }
  # A non-clobbering storel between the two moves is propagated by post-rega
  # copy optimization, eliminating the redundant move back into %$arg.
  arg=rdi; [ "$t" = amd64_win ] && arg=rcx
  n_mb=$(count "$s" mb "^[[:space:]]*movq[[:space:]]+%[a-z0-9]+, %$arg\$")
  n_st=$(count "$s" mbst "^[[:space:]]*movq[[:space:]]+%[a-z0-9]+, %$arg\$")
  [ "$n_st" -eq "$n_mb" ] \
    || { fn_lines "$s" mb >&2; fn_lines "$s" mbst >&2; fail "$t: mbst move count into %$arg ($n_st) should match mb ($n_mb: non-clobbering store between)"; }
  # B. the stubs
  if [ "$t" = amd64_win ]; then
    python3 -SB -E "$HERE/../p164_qbe_arm64_rc_stubs_bti/check_coff.py" "$QBE" "$t" "$HERE/rs.ssa" "$TMP_DIR"
    continue
  fi
  if [ "$t" = amd64_apple ]; then
    n=$(grep -cE "$stub" "$s" || true)
    [ "$n" -eq 0 ] || fail "$t: $n calls of an RC stub"
    continue
  fi
  [ "$(count "$s" rc_bl "$stub")" -eq 2 ] && [ "$(count "$s" rc_bl "$plain")" -eq 0 ] \
    && [ "$(count "$s" rc_bl '^[[:space:]]*movq[[:space:]]+%[a-z0-9]+, %rdi$')" -eq 0 ] \
    || { fn_lines "$s" rc_bl >&2; fail "$t: rc_bl must call two stubs, no move into %rdi"; }
  body=$(fn_lines "$s" rc_tailcs)
  echo "$body" | grep -E '^[[:space:]]+[a-z]' | tail -n 1 | grep -qE '^[[:space:]]*jmp[[:space:]]+pion_rc_dec(@plt)?$' \
    && echo "$body" | grep -qE '^[[:space:]]*movq[[:space:]]+%(rbx|r1[2-5]), %rdi$' \
    && echo "$body" | grep -qE '^[[:space:]]*popq[[:space:]]+%(rbx|r1[2-5])$' \
    || { echo "$body" >&2; fail "$t: rc_tailcs must keep movq %rbx/%r12-15, %rdi and end with pops + jmp pion_rc_dec"; }
  for fb in rc_ftail:dec rc_finc:inc; do
    f=${fb%%:*}; op=${fb#*:}
    body=$(fn_lines "$s" "$f")
    echo "$body" | grep -qE "^[[:space:]]*jmp[[:space:]]+pion_rc_${op}_rsi(@plt)?\$" \
      && [ "$(echo "$body" | grep -E '^[[:space:]]+[a-z]' | grep -cvE '^[[:space:]]*jmp')" -eq 0 ] \
      || { echo "$body" >&2; fail "$t: $f must be one jmp pion_rc_${op}_rsi (no endbr64)"; }
  done
  [ "$(count "$s" pion_init_const_rc "$stub")" -eq 0 ] && [ "$(count "$s" pion_init_const_rc "$plain")" -eq 2 ] \
    || { fn_lines "$s" pion_init_const_rc >&2; fail "$t: startup code (pion_init_const_rc) must keep its moves, no stub"; }
  body=$(fn_lines "$s" rc_other)
  echo "$body" | grep -qE '^[[:space:]]*movq[[:space:]]+%rsi, %rdi$' \
    && echo "$body" | grep -qE '^[[:space:]]*jmp[[:space:]]+rc_other_fn(@plt)?$' \
    || { echo "$body" >&2; fail "$t: rc_other must keep movq %rsi, %rdi; jmp rc_other_fn"; }
done
echo "[PASS] amd64_sysv / amd64_apple / amd64_win text asm: move back dropped (l only, across a fall-through), RC stubs (not after an epilogue popping the register)"

run_host() { # $1 asm|obj
  for f in rs xb; do
    if [ "$1" = asm ]; then
      "$CC" -c "$TMP_DIR/${f}_amd64_sysv.s" -o "$TMP_DIR/${f}_asm.o"
    else
      "$QBE" -t amd64_sysv --obj -o "$TMP_DIR/${f}_obj.o" "$HERE/$f.ssa"
    fi
  done
  "$CC" -O1 "$HERE/driver.c" "$TMP_DIR/rs_$1.o" "$TMP_DIR/xb_$1.o" -o "$TMP_DIR/run_$1"
  OUT=$("$TMP_DIR/run_$1")
  [ "$OUT" = "$EXPECT" ] || fail "amd64_sysv $1 execution:
$OUT
(expected)
$EXPECT"
  echo "[PASS] amd64_sysv $1 execution (bad_tailcs mutation control records the sentinel)"
}

# ELF (objdump of binutils or LLVM): the raw bytes of every text section and
# every relocation as section, offset, type and symbol+addend.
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

IS_LINUX_X64=0
case "$(uname -s):$(uname -m)" in
  Linux:x86_64|Linux:amd64) IS_LINUX_X64=1 ;;
esac

if [ "$IS_LINUX_X64" = 1 ]; then
  run_host asm
  run_host obj
  if command -v objdump >/dev/null 2>&1; then
    for f in rs xb; do
      elf_dump "$TMP_DIR/${f}_asm.o" "$TMP_DIR/${f}_asm.dump"
      elf_dump "$TMP_DIR/${f}_obj.o" "$TMP_DIR/${f}_obj.dump"
      if ! cmp -s "$TMP_DIR/${f}_asm.dump" "$TMP_DIR/${f}_obj.dump"; then
        diff "$TMP_DIR/${f}_asm.dump" "$TMP_DIR/${f}_obj.dump" | head -40 >&2
        fail "x86_64 ELF $f.ssa: --obj differs from the assembler's object"
      fi
    done
    grep -qE 'R_X86_64_PLT32 pion_rc_dec_r[a-z0-9]+-0x0*4$' "$TMP_DIR/rs_obj.dump" \
      || fail "x86_64 ELF: no PLT32 relocation to an RC stub"
    echo "[PASS] x86_64 ELF: --obj == assembler (text bytes + relocations)"
  fi
else
  echo "[SKIP] P165 execution: no Linux x86_64 host"
fi

# 4. The runtime defines the stubs the compiler calls on x86_64 ELF and COFF.
RT="${PION_RT_LIB:-}"
if [ -n "$RT" ] && [ -f "$RT" ]; then
  have=$(nm "$RT" 2>/dev/null | awk '$2 == "T" || $2 == "t" { print $3 }' | sed 's/^_//' \
    | grep -E '^pion_rc_(inc|dec)_r[a-z0-9]+$' | sort | tr '\n' ' ' || true)
  win=0
  case "$(uname -s)" in
    MINGW*|MSYS*|CYGWIN*)
      . "$ROOT_DIR/scripts/win-arch.sh"
      if [ "$(pion_win_arch "$CC")" = x86_64 ]; then
        win=1
        REGS=$(echo "$REGS" | sed 's/rcx/rdi/')
      fi ;;
  esac
  if [ "$IS_LINUX_X64" = 1 ] || [ "$win" = 1 ]; then
    want=$(for r in $REGS; do echo "pion_rc_dec_$r"; echo "pion_rc_inc_$r"; done | sort | tr '\n' ' ')
    [ "$have" = "$want" ] || fail "runtime RC stubs: have [$have], want [$want]"
    if [ "$win" = 0 ] && command -v readelf >/dev/null 2>&1; then
      n=$(readelf -sW "$RT" | awk '$8 ~ /^pion_rc_(inc|dec)_r[a-z0-9]+$/ && $7 != "UND" && $6 == "HIDDEN"' | wc -l | tr -d ' ')
      [ "$n" -eq 26 ] || fail "runtime RC stubs: $n hidden (want 26)"
    fi
    echo "[PASS] $RT defines the 26 x86_64 RC stubs"
  else
    [ -z "$have" ] || fail "runtime x86_64 RC stubs on $(uname -s):$(uname -m): [$have] (x86_64 ELF or COFF only)"
    echo "[PASS] $RT defines no x86_64 RC stub off x86_64 ELF and COFF"
  fi
fi

# 5. Linux x86_64: an ordinary lazy-binding shared object (`-shared -Wl,-z,lazy`, no
#    -Bsymbolic) linking the runtime calls the stubs directly: hidden, so no PLT slot
#    (whose lazy binding may clobber registers that carry no argument) and no dynamic
#    export; calls through r10 (caller-saved) and r12 (callee-saved), first and
#    second, reach the object.
if [ -n "$RT" ] && [ -f "$RT" ] && [ "$IS_LINUX_X64" = 1 ]; then
  cat > "$TMP_DIR/so.c" <<'CEOF'
#include "pion_rt.h"
__asm__(".text\n.globl so_dec_r10\nso_dec_r10:\n"
	"subq $8, %rsp\nmovq %rdi, %r10\nxorl %edi, %edi\ncall pion_rc_dec_r10\naddq $8, %rsp\nret\n"
	".globl so_inc_r12\nso_inc_r12:\n"
	"pushq %r12\nmovq %rdi, %r12\nxorl %edi, %edi\ncall pion_rc_inc_r12\npopq %r12\nret\n");
CEOF
  cat > "$TMP_DIR/so_main.c" <<'CEOF'
#include <stdio.h>
#include "pion_rt.h"
void so_dec_r10(void *);
void so_inc_r12(void *);
int main(void) {
	void *o = pion_alloc(8, 1, 0);
	PionHeader *h = (PionHeader *)o - 1;
	pion_rc_inc(o); pion_rc_inc(o);   /* 3 */
	so_dec_r10(o);                    /* first call: 2 */
	so_dec_r10(o);                    /* 1 */
	printf("rc=%u ", (unsigned)h->local_rc);
	so_inc_r12(o); so_inc_r12(o);     /* 3 */
	printf("rc=%u\n", (unsigned)h->local_rc);
	return 0;
}
CEOF
  "$CC" -fPIC -shared -Wl,-z,lazy -I"$ROOT_DIR/runtime" "$TMP_DIR/so.c" -Wl,--whole-archive "$RT" -Wl,--no-whole-archive \
    -lm -lpthread -o "$TMP_DIR/libso.so"
  readelf -rW "$TMP_DIR/libso.so" > "$TMP_DIR/so.rel" || fail "lazy .so: readelf -r failed"
  readelf --dyn-syms -W "$TMP_DIR/libso.so" > "$TMP_DIR/so.dyn" || fail "lazy .so: readelf --dyn-syms failed"
  if grep -E 'pion_rc_(inc|dec)_r[a-z0-9]+' "$TMP_DIR/so.rel" >&2; then
    fail "lazy .so: relocations (PLT slots) for RC stubs"
  fi
  if grep -E 'pion_rc_(inc|dec)_r[a-z0-9]+' "$TMP_DIR/so.dyn" >&2; then
    fail "lazy .so: RC stubs exported"
  fi
  "$CC" -I"$ROOT_DIR/runtime" "$TMP_DIR/so_main.c" -L"$TMP_DIR" -lso -Wl,-rpath,"$TMP_DIR" -o "$TMP_DIR/so_main"
  OUT=$(LD_BIND_NOT=1 "$TMP_DIR/so_main") || fail "lazy .so: run failed"
  [ "$OUT" = "rc=1 rc=3" ] || fail "lazy .so: $OUT (want rc=1 rc=3)"
  echo "[PASS] lazy -shared x86_64 ELF: stubs hidden (no PLT slot, no export), r10 / r12 calls reach the object"
fi
echo "P165 x86_64 move back + RC register stubs: OK"
