#!/bin/sh
# P164: three ARM64 code-size cuts (vendor/qbe/arm64/emit.c and macho.c;
# text asm and --obj agree byte for byte):
#   A. functions start with `bti c` (hint #34) only on ELF: Apple platforms
#      never enforce BTI (arm64_apple has none, arm64 keeps one per function);
#   B. the move back of the move just emitted (`mov xA, xB` then
#      `mov xB, xA`, adjacent, class l) goes (mb); class w (mbw) and an
#      instruction in between (mbst) keep it;
#   C. `mov x0, xN` + a direct call of pion_rc_dec / pion_rc_inc becomes a
#      call of the runtime's stub pion_rc_{dec,inc}_xN (bl, and b for a tail
#      call), except a tail call with a frame on a callee-saved register its
#      epilogue reloads (rc_tailcs keeps mov x0, x19 and b pion_rc_dec), and
#      never on Windows.
# 1. text asm of arm64 / arm64_apple / arm64_win checks the shapes above;
# 2. on the host, text asm and --obj run the fixtures to the expected trace
#    (a stub entered with the wrong register, or after the epilogue reloaded
#    it, records another value); far.ssa takes the layout-only pass of the
#    object encoder (a function past 32 KiB with a tbz candidate);
# 3. the direct object encoder and the system assembler agree on the raw
#    bytes of every text section and on every relocation: arm64 Mach-O and
#    arm64 ELF on Darwin;
# 4. with a runtime archive (PION_RT_LIB) built for ARM64 outside Windows, it
#    defines exactly the stubs the compiler may call.
set -eu

QBE="${PION_QBE:-${1:-}}"
HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT_DIR=$(CDPATH= cd -- "$HERE/../../.." && pwd)
[ -n "$QBE" ] || QBE="$ROOT_DIR/out/qbe"
CC="${CC:-cc}"
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

N=3000
awk -v n="$N" 'BEGIN {
  print "export function l $rcfar(w %x, l %y) {"
  print "@start"
  print "\t%b =w and %x, 4"
  print "\tjnz %b, @n1, @n2"
  print "@n1"
  print "\tcall $pion_rc_inc(l %y)"
  print "\tjmp @m"
  print "@n2"
  print "\tcall $pion_rc_dec(l %y)"
  print "\tjmp @m"
  print "@m"
  print "\t%a0 =l copy %y"
  for (i = 1; i <= n; i++)
    printf "\t%%s%d =l add %%a%d, %%y\n\t%%a%d =l xor %%s%d, %d\n", i, i - 1, i, i, i
  printf "\tret %%a%d\n", n
  print "}"
}' > "$TMP_DIR/far.ssa"
EXPECT="mb=1235017 mbw=4007 mbst=8548 glob=777
rc_bl=3000 inc:2000 dec:1000 inc:4000 dec:3000 dec:6000 inc:8000 oth:a000
rcfar=1 dec:100 inc:101 dec:102 inc:103"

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
# adjacent `mov rA, rB` + `mov rB, rA` ($3: x or w), no label between
pairs() {
  fn_lines "$1" "$2" | awk -v r="$3" '
    /^\t/ { if ($1 == "mov" && pa != "" && $2 == pb "," && $3 == pa) n++
            if ($1 == "mov" && $2 ~ ("^" r "[0-9]+,$") && $3 ~ ("^" r "[0-9]+$")) { pa = substr($2, 1, length($2) - 1); pb = $3 } else { pa = ""; pb = "" }
            next }
    { pa = ""; pb = "" }
    END { print n + 0 }'
}

for t in arm64 arm64_apple arm64_win; do
  "$QBE" -t "$t" -o "$TMP_DIR/rs_$t.s" "$HERE/rs.ssa"
  "$QBE" -t "$t" -o "$TMP_DIR/far_$t.s" "$TMP_DIR/far.ssa"
done

# A. bti c: one per function on arm64 ELF, none on Apple (nor Windows).
nfn=$(grep -c '^export function' "$HERE/rs.ssa")
n=$(grep -cE '^[[:space:]]*hint[[:space:]]+#34$' "$TMP_DIR/rs_arm64.s" || true)
[ "$n" -eq "$nfn" ] || fail "arm64: $n hint #34 for $nfn functions"
for t in arm64_apple arm64_win; do
  n=$(grep -cE 'hint[[:space:]]+#34' "$TMP_DIR/rs_$t.s" "$TMP_DIR/far_$t.s" | awk -F: '{ s += $NF } END { print s }')
  [ "$n" -eq 0 ] || fail "$t: $n hint #34 (want none)"
done
echo "[PASS] bti c: arm64 ELF one per function, arm64_apple / arm64_win none"

stub='^[[:space:]]*bl?[[:space:]]+_?pion_rc_(inc|dec)_x[0-9]+$'
plain='^[[:space:]]*bl?[[:space:]]+_?pion_rc_(inc|dec)$'
for t in arm64 arm64_apple arm64_win; do
  # B. the move back
  [ "$(pairs "$TMP_DIR/rs_$t.s" mb x)" -eq 0 ] || { fn_lines "$TMP_DIR/rs_$t.s" mb >&2; fail "$t: mb keeps a move back"; }
  [ "$(count "$TMP_DIR/rs_$t.s" mb '^[[:space:]]*mov[[:space:]]+x0, x(19|2[0-8])$')" -eq 1 ] \
    || { fn_lines "$TMP_DIR/rs_$t.s" mb >&2; fail "$t: mb must move its parameter back into x0 once (second call)"; }
  [ "$(pairs "$TMP_DIR/rs_$t.s" mbw w)" -ge 1 ] || { fn_lines "$TMP_DIR/rs_$t.s" mbw >&2; fail "$t: mbw lost a class w move back"; }
  [ "$(count "$TMP_DIR/rs_$t.s" mbst '^[[:space:]]*mov[[:space:]]+x0, x(19|2[0-8])$')" -eq 2 ] \
    || { fn_lines "$TMP_DIR/rs_$t.s" mbst >&2; fail "$t: mbst must keep both moves into x0 (a store between)"; }
  # C. the stubs
  if [ "$t" = arm64_win ]; then
    n=$(grep -cE "$stub" "$TMP_DIR/rs_$t.s" "$TMP_DIR/far_$t.s" | awk -F: '{ s += $NF } END { print s }')
    [ "$n" -eq 0 ] || fail "$t: $n calls of an RC stub (Windows takes none)"
    continue
  fi
  [ "$(count "$TMP_DIR/rs_$t.s" rc_bl "$stub")" -eq 2 ] && [ "$(count "$TMP_DIR/rs_$t.s" rc_bl "$plain")" -eq 0 ] \
    || { fn_lines "$TMP_DIR/rs_$t.s" rc_bl >&2; fail "$t: rc_bl must call two stubs"; }
  body=$(fn_lines "$TMP_DIR/rs_$t.s" rc_tailcs)
  echo "$body" | grep -E '^[[:space:]]+[a-z]' | tail -n 1 | grep -qE '^[[:space:]]*b[[:space:]]+_?pion_rc_dec$' \
    && echo "$body" | grep -qE '^[[:space:]]*mov[[:space:]]+x0, x(19|2[0-8])$' \
    || { echo "$body" >&2; fail "$t: rc_tailcs must keep mov x0, x19..x28 and end with b pion_rc_dec"; }
  for fb in rc_ftail:dec rc_finc:inc; do
    f=${fb%%:*}; op=${fb#*:}
    body=$(fn_lines "$TMP_DIR/rs_$t.s" "$f")
    echo "$body" | grep -E -v '^[[:space:]]*hint' | grep -qE "^[[:space:]]*b[[:space:]]+_?pion_rc_${op}_x1\$" \
      && [ "$(echo "$body" | grep -cE '^[[:space:]]*(hint|b)[[:space:]]')" -eq "$(echo "$body" | grep -cE '^[[:space:]]+[a-z]')" ] \
      || { echo "$body" >&2; fail "$t: $f must be one b pion_rc_${op}_x1"; }
  done
  body=$(fn_lines "$TMP_DIR/rs_$t.s" rc_other)
  echo "$body" | grep -qE '^[[:space:]]*mov[[:space:]]+x0, x1$' \
    && echo "$body" | grep -qE '^[[:space:]]*b[[:space:]]+_?rc_other_fn$' \
    || { echo "$body" >&2; fail "$t: rc_other must keep mov x0, x1; b rc_other_fn"; }
  [ "$(count "$TMP_DIR/far_$t.s" rcfar "$stub")" -eq 2 ] || { fail "$t: rcfar must call two stubs"; }
done
echo "[PASS] arm64 / arm64_apple / arm64_win text asm: move back dropped (l only), RC stubs (not after a reloading epilogue, not on Windows)"

run_host() { # $1 target, $2 asm|obj
  for f in rs far; do
    src="$HERE/$f.ssa"
    [ "$f" = far ] && src="$TMP_DIR/far.ssa"
    if [ "$2" = asm ]; then
      "$CC" -c "$TMP_DIR/${f}_$1.s" -o "$TMP_DIR/${f}_$1_asm.o"
    else
      "$QBE" -t "$1" --obj -o "$TMP_DIR/${f}_$1_obj.o" "$src"
    fi
  done
  "$CC" -O1 -DFAR_N="$N" "$HERE/driver.c" "$TMP_DIR/rs_$1_$2.o" "$TMP_DIR/far_$1_$2.o" -o "$TMP_DIR/run_$1_$2"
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
  Darwin:arm64)
    run_host arm64_apple asm
    run_host arm64_apple obj
    for f in rs far; do
      macho_dump "$TMP_DIR/${f}_arm64_apple_asm.o" "$TMP_DIR/${f}_asm.dump"
      macho_dump "$TMP_DIR/${f}_arm64_apple_obj.o" "$TMP_DIR/${f}_obj.dump"
      same "arm64 Mach-O $f.ssa" "$TMP_DIR/${f}_asm.dump" "$TMP_DIR/${f}_obj.dump"
    done
    echo "[PASS] arm64 Mach-O: --obj == assembler (text bytes + relocations)"
    if command -v objdump >/dev/null 2>&1 \
       && "$CC" --target=aarch64-linux-gnu -c "$TMP_DIR/rs_arm64.s" -o "$TMP_DIR/ers_asm.o" 2>/dev/null; then
      "$CC" --target=aarch64-linux-gnu -c "$TMP_DIR/far_arm64.s" -o "$TMP_DIR/efar_asm.o"
      "$QBE" -t arm64 --obj -o "$TMP_DIR/ers_obj.o" "$HERE/rs.ssa"
      "$QBE" -t arm64 --obj -o "$TMP_DIR/efar_obj.o" "$TMP_DIR/far.ssa"
      for f in ers efar; do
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
    echo "[SKIP] P164 execution: no ARM64 host"
    ;;
esac

# 4. The runtime defines the stubs the compiler calls: x1-x15 and x19-x28.
RT="${PION_RT_LIB:-}"
if [ -n "$RT" ] && [ -f "$RT" ]; then
  have=$(nm "$RT" 2>/dev/null | awk '$2 == "T" || $2 == "t" { print $3 }' | sed 's/^_//' \
    | grep -E '^pion_rc_(inc|dec)_x[0-9]+$' | sort | tr '\n' ' ' || true)
  case "$(uname -s):$(uname -m)" in
    MINGW*|MSYS*|CYGWIN*)
      [ -z "$have" ] || fail "runtime RC stubs on Windows: [$have] (none)"
      echo "[PASS] $RT defines no RC stub on Windows" ;;
    *:arm64|*:aarch64)
      want=$(for r in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 19 20 21 22 23 24 25 26 27 28; do
        echo "pion_rc_dec_x$r"; echo "pion_rc_inc_x$r"; done | sort | tr '\n' ' ')
      [ "$have" = "$want" ] || fail "runtime RC stubs: have [$have], want [$want]"
      echo "[PASS] $RT defines the 50 RC stubs" ;;
    *)
      [ -z "$have" ] || fail "runtime RC stubs on $(uname -m): [$have] (ARM64 only)"
      echo "[PASS] $RT defines no RC stub off ARM64" ;;
  esac
fi

# 5. Linux ARM64: an ordinary lazy-binding shared object (`-shared -Wl,-z,lazy`, no
#    -Bsymbolic) linking the runtime calls the stubs directly: hidden, so no PLT slot
#    (whose lazy binding saves x0-x9 only and would clobber x10-x15 first) and no
#    dynamic export; calls through x10 and x19, first and second, reach the object.
if [ -n "$RT" ] && [ -f "$RT" ] && [ "$(uname -s):$(uname -m)" = Linux:aarch64 ]; then
  cat > "$TMP_DIR/so.c" <<'CEOF'
#include "pion_rt.h"
/* x10 (caller-saved, past what lazy binding saves) and x19 (callee-saved) */
__asm__(".text\n.p2align 2\n.globl so_dec_x10\nso_dec_x10:\n"
	"stp x29, x30, [sp, -16]!\nmov x10, x0\nmov x0, xzr\nbl pion_rc_dec_x10\nldp x29, x30, [sp], 16\nret\n"
	".globl so_inc_x19\nso_inc_x19:\n"
	"stp x29, x30, [sp, -32]!\nstr x19, [sp, 16]\nmov x19, x0\nmov x0, xzr\nbl pion_rc_inc_x19\n"
	"ldr x19, [sp, 16]\nldp x29, x30, [sp], 32\nret\n");
CEOF
  cat > "$TMP_DIR/so_main.c" <<'CEOF'
#include <stdio.h>
#include "pion_rt.h"
void so_dec_x10(void *);
void so_inc_x19(void *);
int main(void) {
	void *o = pion_alloc(8, 1, 0);
	PionHeader *h = (PionHeader *)o - 1;
	pion_rc_inc(o); pion_rc_inc(o);   /* 3 */
	so_dec_x10(o);                    /* first call: 2 */
	so_dec_x10(o);                    /* 1 */
	printf("rc=%u ", (unsigned)h->local_rc);
	so_inc_x19(o); so_inc_x19(o);     /* 3 */
	printf("rc=%u\n", (unsigned)h->local_rc);
	return 0;
}
CEOF
  "$CC" -fPIC -shared -Wl,-z,lazy -I"$ROOT_DIR/runtime" "$TMP_DIR/so.c" -Wl,--whole-archive "$RT" -Wl,--no-whole-archive \
    -lm -lpthread -o "$TMP_DIR/libso.so"
  readelf -rW "$TMP_DIR/libso.so" > "$TMP_DIR/so.rel" || fail "lazy .so: readelf -r failed"
  readelf --dyn-syms -W "$TMP_DIR/libso.so" > "$TMP_DIR/so.dyn" || fail "lazy .so: readelf --dyn-syms failed"
  if grep -E 'pion_rc_(inc|dec)_x[0-9]+' "$TMP_DIR/so.rel" >&2; then
    fail "lazy .so: relocations (PLT slots) for RC stubs"
  fi
  if grep -E 'pion_rc_(inc|dec)_x[0-9]+' "$TMP_DIR/so.dyn" >&2; then
    fail "lazy .so: RC stubs exported"
  fi
  "$CC" -I"$ROOT_DIR/runtime" "$TMP_DIR/so_main.c" -L"$TMP_DIR" -lso -Wl,-rpath,"$TMP_DIR" -o "$TMP_DIR/so_main"
  OUT=$(LD_BIND_NOT=1 "$TMP_DIR/so_main") || fail "lazy .so: run failed"
  [ "$OUT" = "rc=1 rc=3" ] || fail "lazy .so: $OUT (want rc=1 rc=3)"
  echo "[PASS] lazy -shared ARM64 ELF: stubs hidden (no PLT slot, no export), x10 / x19 calls reach the object"
fi
echo "P164 ARM64 bti c (ELF only) + move back + RC register stubs: OK"
