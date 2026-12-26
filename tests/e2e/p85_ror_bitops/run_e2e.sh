#!/bin/sh
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "=== P85 E2E: Hardware ROR + Bitops (rotate/clz/ctz/popcnt) + Method Arity Check ==="

cat > "$TMP_DIR/main.pion" <<'EOF'
fn check_u32(x : UInt, n : Int) -> String {
  let rl = x.rotate_left(n)
  let rr = x.rotate_right(n)
  let lz = x.leading_zeros()
  let tz = x.trailing_zeros()
  let co = x.count_ones()
  let i_or = (x << 7) | (x >> 25)
  let i_xor = (x >> 13) ^ (x << 19)
  let i_add = (x << 5) + (x >> 27)
  let i_var_r = (x >> n) | (x << (32 - n))
  let i_var_l = (x << n) | (x >> (32 - n))
  if i_or != x.rotate_left(7) || i_xor != x.rotate_right(13) || i_add != x.rotate_left(5) {
    return "BAD_IDIOM_CONST"
  }
  if i_var_r != rr || i_var_l != rl {
    return "BAD_IDIOM_VAR"
  }
  "\{rl}:\{rr}:\{lz}:\{tz}:\{co}"
}

fn check_i32(x : Int, n : Int) -> String {
  let rl = x.rotate_left(n)
  let rr = x.rotate_right(n)
  let lz = x.leading_zeros()
  let tz = x.trailing_zeros()
  let co = x.count_ones()
  "\{rl}:\{rr}:\{lz}:\{tz}:\{co}"
}

fn check_u64(x : UInt64, n : Int) -> String {
  let rl = x.rotate_left(n)
  let rr = x.rotate_right(n)
  let lz = x.leading_zeros()
  let tz = x.trailing_zeros()
  let co = x.count_ones()
  let i_or = (x << 11) | (x >> 53)
  let i_xor = (x >> 17) ^ (x << 47)
  let i_add = (x << 29) + (x >> 35)
  let i_var_r = (x >> n) | (x << (64 - n))
  let i_var_l = (x << n) | (x >> (64 - n))
  if i_or != x.rotate_left(11) || i_xor != x.rotate_right(17) || i_add != x.rotate_left(29) {
    return "BAD_IDIOM64_CONST"
  }
  if i_var_r != rr || i_var_l != rl {
    return "BAD_IDIOM64_VAR"
  }
  "\{rl}:\{rr}:\{lz}:\{tz}:\{co}"
}

fn check_i64(x : Int64, n : Int) -> String {
  let rl = x.rotate_left(n)
  let rr = x.rotate_right(n)
  let lz = x.leading_zeros()
  let tz = x.trailing_zeros()
  let co = x.count_ones()
  "\{rl}:\{rr}:\{lz}:\{tz}:\{co}"
}

fn sh_u(x : UInt, k : UInt) -> UInt { x >> (1 + k) }
fn sh_i(x : UInt, n : Int) -> UInt { x << (32 - n) }

fn amount() -> Int {
  1
}

fn sh_signed_div(x : UInt, n : Int) -> UInt {
  x << (1 + (1 / n))
}

fn sh_nested_uint(x : UInt, k : UInt, n : Int) -> UInt {
  x >> (1 + (k << n))
}

fn sh_shadow_closure(x : UInt, amount : () -> UInt) -> UInt {
  x >> (1 + amount())
}

fn sh_byte_div(x : Byte) -> Byte {
  x << (256 / 128)
}

pub fn main(w : World) -> Int {
  // R3-A + R4 + R5 shift RHS signed div, nested UInt shift, local closure shadowing & Byte shift div
  if sh_signed_div(1U, -1) != 1U {
    io_println(w, "FAIL: sh_signed_div")
    return 1
  }
  if sh_nested_uint(0xF000U, 1U, 2) != (0xF000U >> 5U) {
    io_println(w, "FAIL: sh_nested_uint")
    return 1
  }
  if sh_shadow_closure(0xF000U, fn() { 2U }) != (0xF000U >> 3U) {
    io_println(w, "FAIL: sh_shadow_closure")
    return 1
  }
  if sh_byte_div((1).to_byte()).to_int() != 4 {
    io_println(w, "FAIL: sh_byte_div")
    return 1
  }
  if sh_u(0x80U, 2U) != 0x10U || sh_i(1U, 24) != 256U {
    io_println(w, "FAIL: shift rhs typing")
    return 1
  }
  let shifts : Array[Int] = [0, 1, 7, 31, 32, 33, 63, 64, -1]
  let u32s : Array[UInt] = [0U, 1U, 2147483648U, 4294967295U, 305419896U]
  let i32s : Array[Int] = [0, 1, -1, -2147483648, 305419896]
  let u64s : Array[UInt64] = [0UL, 1UL, 9223372036854775808UL, 18446744073709551615UL, 81985529216486895UL]
  let i64s : Array[Int64] = [0L, 1L, -1L, -9223372036854775808L, 81985529216486895L]

  // Exact spot checks for boundary invariants
  if (0U).leading_zeros() != 32 || (0U).trailing_zeros() != 32 || (0U).count_ones() != 0 {
    io_println(w, "FAIL: u32 zero")
    return 1
  }
  if (0UL).leading_zeros() != 64 || (0UL).trailing_zeros() != 64 || (0UL).count_ones() != 0 {
    io_println(w, "FAIL: u64 zero")
    return 1
  }
  if (-1).leading_zeros() != 0 || (-1).trailing_zeros() != 0 || (-1).count_ones() != 32 {
    io_println(w, "FAIL: i32 -1")
    return 1
  }
  if (-1L).leading_zeros() != 0 || (-1L).trailing_zeros() != 0 || (-1L).count_ones() != 64 {
    io_println(w, "FAIL: i64 -1")
    return 1
  }
  if (1U).rotate_right(1) != 2147483648U || (2147483648U).rotate_left(1) != 1U {
    io_println(w, "FAIL: u32 wrap")
    return 1
  }
  if (1UL).rotate_right(1) != 9223372036854775808UL || (9223372036854775808UL).rotate_left(1) != 1UL {
    io_println(w, "FAIL: u64 wrap")
    return 1
  }

  let mut si = 0
  while si < shifts.length() {
    let n = shifts[si]
    let mut i = 0
    while i < u32s.length() {
      io_println(w, "u32[\{i},\{n}]=" + check_u32(u32s[i], n))
      io_println(w, "i32[\{i},\{n}]=" + check_i32(i32s[i], n))
      io_println(w, "u64[\{i},\{n}]=" + check_u64(u64s[i], n))
      io_println(w, "i64[\{i},\{n}]=" + check_i64(i64s[i], n))
      i = i + 1
    }
    si = si + 1
  }
  io_println(w, "P85_OK")
  0
}
EOF

# 1. Native dev run
"$PIONC" build -o "$TMP_DIR/p85_dev" "$TMP_DIR/main.pion"
"$TMP_DIR/p85_dev" > "$TMP_DIR/out_dev.txt"
grep -q '^P85_OK$' "$TMP_DIR/out_dev.txt" || { echo "FAIL: native dev did not print P85_OK" >&2; exit 1; }
echo "  1. Native dev: OK"

# 2. Native --release run (direct ELF64 / Mach-O object emission)
"$PIONC" build --release -o "$TMP_DIR/p85_rel" "$TMP_DIR/main.pion"
"$TMP_DIR/p85_rel" > "$TMP_DIR/out_rel.txt"
diff -u "$TMP_DIR/out_dev.txt" "$TMP_DIR/out_rel.txt"
echo "  2. Native --release matches dev byte-for-byte: OK"

# 3. Verify hardware `ror` instruction appears in emitted assembly (x86_64 / arm64)
case "$(uname -m)" in
  x86_64|amd64|arm64|aarch64)
    "$PIONC" build --release --emit-asm "$TMP_DIR/p85_rel.s" -o "$TMP_DIR/p85_rel_asm" "$TMP_DIR/main.pion"
    grep -Eq '\bror[lq]?\b' "$TMP_DIR/p85_rel.s" || { echo "FAIL: no ror instruction in emitted asm" >&2; exit 1; }
    echo "  3. Emitted assembly contains hardware ror: OK"
    ;;
  *)
    echo "  3. Emitted assembly ror check skipped on $(uname -m)"
    ;;
esac

# 4. Wasm32 parity (if node is available)
if command -v node >/dev/null 2>&1; then
  "$PIONC" build --target wasm32 -o "$TMP_DIR/p85.wasm" "$TMP_DIR/main.pion"
  node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/p85.wasm" > "$TMP_DIR/out_wasm.txt"
  diff -u "$TMP_DIR/out_dev.txt" "$TMP_DIR/out_wasm.txt"
  echo "  4. Wasm32 matches Native byte-for-byte: OK"
else
  echo "  4. Wasm32 skipped (node not installed)"
fi

# 5. Method call arity check negative E2E
cat > "$TMP_DIR/bad_arity.pion" <<'EOF'
struct Pair { a : Int }
fn Pair::sum(self : Pair, x : Int, y : Int) -> Int { self.a + x + y }
pub fn main() -> Int {
  let p = Pair::{ a: 1 }
  p.sum(2)
}
EOF
BAD_JSON="$("$PIONC" check --json "$TMP_DIR/bad_arity.pion" || true)"
printf '%s' "$BAD_JSON" | grep -q 'E_TYPE_MISMATCH' || {
  echo "FAIL: expected E_TYPE_MISMATCH for missing method arg, got: $BAD_JSON" >&2
  exit 1
}
echo "  5. Method call arity check (E_TYPE_MISMATCH): OK"

# 6. User-defined Probe::count_ones() MUST NOT be treated as pure_no_trap (R2 P1-4)
cat > "$TMP_DIR/probe_pure.pion" <<'EOF'
struct Probe { id : Int }
fn Probe::count_ones(self : Probe) -> Int {
  let _ = self.id
  panic("method")
}
fn rec(n : Int, p : Probe) -> Int {
  if n <= 0 {
    panic("leaf")
  } else {
    rec(n - 1, p) + p.count_ones()
  }
}
pub fn main() -> Int {
  let p = Probe::{ id: 1 }
  rec(3, p)
}
EOF
"$PIONC" build --release -o "$TMP_DIR/probe_pure" "$TMP_DIR/probe_pure.pion"
set +e
PP_ERR=$("$TMP_DIR/probe_pure" 2>&1)
PP_RC=$?
set -e
test "$PP_RC" -ne 0 || { echo "FAIL: probe_pure did not trap" >&2; exit 1; }
printf '%s' "$PP_ERR" | grep -q "leaf" || {
  echo "FAIL: probe_pure expected 'leaf' panic first, got: $PP_ERR" >&2
  exit 1
}
echo "  6. User Probe::count_ones() preserves evaluation order (leaf before method): OK"

# 7. QBE rotate fusion (vendor/qbe/main.c `fuse_rotate`): rotfuse.ssa's p_* fold to one
#    `ror` each, n_* (sar, counts not summing to W, c == 0, variable count,
#    different values, and/sub, same direction, two different call results)
#    keep their shifts, and every result matches C on 4096 inputs
#    (rotfuse_driver.c; n_twocalls_w(0) must be 0x02000001).
HERE="$ROOT_DIR/tests/e2e/p85_ror_bitops"
QBE="${PION_QBE:-$ROOT_DIR/out/qbe}"
QT=""
case "$(uname -s):$(uname -m)" in
  Linux:x86_64|Linux:amd64) QT=amd64_sysv ;;
  Linux:aarch64|Linux:arm64) QT=arm64 ;;
  Darwin:arm64) QT=arm64_apple ;;
esac
# Text of function $2 in asm $1 (ELF `name:` or Mach-O `_name:`), up to the next
# global label (local block labels are `.L*` on ELF and `L<n>` on Mach-O).
fn_asm() {
  awk -v f="$2" '
    $0 ~ "^_?" f ":" { on = 1; next }
    on && /^_?[A-Za-z_][A-Za-z0-9_]*:/ && !/^L[0-9]+:/ { on = 0 }
    on { print }' "$1"
}
if [ -n "$QT" ] && [ -x "$QBE" ]; then
  "$QBE" -t "$QT" -o "$TMP_DIR/rotfuse.s" "$HERE/rotfuse.ssa"
  for f in p_or_w p_xor_w p_add_w p_or_l p_xor_l p_add_l p_copy_w p_call_w; do
    n=$(fn_asm "$TMP_DIR/rotfuse.s" "$f" | grep -cE '[[:space:]]ror[lq]?[[:space:]]' || true)
    [ "$n" -eq 1 ] || { echo "FAIL: $f: expected one ror, got $n" >&2; fn_asm "$TMP_DIR/rotfuse.s" "$f" >&2; exit 1; }
  done
  for f in n_sar_w n_sar_l n_sum_w n_sum_l n_zero_w n_var_w n_diff_w n_and_w n_sub_w n_same_w n_twocalls_w n_twocalls_l; do
    n=$(fn_asm "$TMP_DIR/rotfuse.s" "$f" | grep -cE '[[:space:]]ror[lq]?[[:space:]]' || true)
    [ "$n" -eq 0 ] || { echo "FAIL: $f: must not fuse into ror" >&2; fn_asm "$TMP_DIR/rotfuse.s" "$f" >&2; exit 1; }
  done
  "${CC:-cc}" -c "$TMP_DIR/rotfuse.s" -o "$TMP_DIR/rotfuse.o"
  "${CC:-cc}" -O1 "$HERE/rotfuse_driver.c" "$TMP_DIR/rotfuse.o" -o "$TMP_DIR/rotfuse"
  "$TMP_DIR/rotfuse" | grep -q '^ROTFUSE_OK$' || { echo "FAIL: rotfuse results differ from C" >&2; "$TMP_DIR/rotfuse" >&2; exit 1; }
  echo "  7. QBE rotate fusion: 8 idioms -> ror, 12 non-rotations kept, results match C: OK"
else
  echo "  7. QBE rotate fusion skipped on $(uname -s) $(uname -m)"
fi

# 8. ARX kernel with 16 live words (arx.pion): written with shift pairs, it must
#    get its 32 rotations as `ror` and keep its spills near the minimum the
#    block-local next-use eviction order gives (vendor/qbe/spill.c, amd64 only):
#    amd64 80 stack accesses (227 with the cost-only order), arm64 4 (callee
#    saves; its 28 registers hold all 16 words).
"$PIONC" build --release --emit-asm "$TMP_DIR/arx.s" -o "$TMP_DIR/arx" "$HERE/arx.pion"
"$TMP_DIR/arx" | grep -q '^ARX 631782994$' || { echo "FAIL: arx checksum" >&2; "$TMP_DIR/arx" >&2; exit 1; }
ARX_FN=$(grep -oE '^_?[A-Za-z0-9_]*fn_arx_mix:' "$TMP_DIR/arx.s" | head -1 | sed 's/^_//; s/:$//')
fn_asm "$TMP_DIR/arx.s" "$ARX_FN" > "$TMP_DIR/arx_fn.s"
ARX_ROR=$(grep -cE '[[:space:]]ror[lq]?[[:space:]]' "$TMP_DIR/arx_fn.s" || true)
ARX_STK=$(grep -cE '\[(x29|sp)|\((%rbp|%rsp)\)' "$TMP_DIR/arx_fn.s" || true)
case "$(uname -m)" in
  x86_64|amd64) ARX_MAX=140 ;;
  arm64|aarch64) ARX_MAX=24 ;;
  *) ARX_MAX="" ;;
esac
if [ -n "$ARX_MAX" ]; then
  [ "$ARX_ROR" -ge 32 ] || { echo "FAIL: arx_mix: $ARX_ROR ror (< 32)" >&2; exit 1; }
  [ "$ARX_STK" -le "$ARX_MAX" ] || { echo "FAIL: arx_mix: $ARX_STK stack accesses (> $ARX_MAX)" >&2; exit 1; }
  echo "  8. ARX kernel: $ARX_ROR ror, $ARX_STK stack accesses (<= $ARX_MAX), checksum: OK"
else
  echo "  8. ARX kernel: checksum OK (asm bounds skipped on $(uname -m))"
fi

# 9. QBE bitopt (Known-Bits + Demanded-Bits): verify mask elimination counts,
#    5-target codegen (text + --obj + -K), rv64 shift legality, and bit-exact execution.
if [ -n "$QT" ] && [ -x "$QBE" ]; then
  for bt in amd64_sysv amd64_win arm64 arm64_apple; do
    "$QBE" -K -t "$bt" -o "$TMP_DIR/bitopt.$bt.s" "$HERE/bitopt.ssa"
    "$QBE" -K -t "$bt" --obj -o "$TMP_DIR/bitopt.$bt.o" "$HERE/bitopt.ssa"
  done
  "$QBE" -K -t rv64 -o "$TMP_DIR/bitopt.rv64.s" "$HERE/bitopt.ssa"
  if grep -E '[[:space:]]sll[iw]?[[:space:]].*,[[:space:]]*-1([^0-9]|$)' "$TMP_DIR/bitopt.rv64.s" >/dev/null 2>&1; then
    echo "FAIL: rv64 bitopt emitted illegal negative shift count" >&2
    grep -E '[[:space:]]sll[iw]?[[:space:]].*,[[:space:]]*-1([^0-9]|$)' "$TMP_DIR/bitopt.rv64.s" >&2
    exit 1
  fi
  cp "$TMP_DIR/bitopt.$QT.s" "$TMP_DIR/bitopt.s"
  check_and_cnt() {
    f="$1"; want="$2"
    got=$(fn_asm "$TMP_DIR/bitopt.s" "$f" | grep -cE '[[:space:]]and[lq]?[[:space:]]' || true)
    [ "$got" -eq "$want" ] || { echo "FAIL: $f: expected $want and insn(s), got $got" >&2; fn_asm "$TMP_DIR/bitopt.s" "$f" >&2; exit 1; }
  }
  check_and_cnt bo_fwd_masks 0
  check_and_cnt bo_fwd_add 0
  check_and_cnt bo_fwd_mul 2
  check_and_cnt bo_fwd_extub_shr 0
  check_and_cnt bo_bwd_chain 1
  check_and_cnt bo_bwd_loop 1
  check_and_cnt bo_adv_double_mask 1
  check_and_cnt bo_adv_multiuse 1
  check_and_cnt bo_adv_kw_kl 1
  check_and_cnt bo_bwd_storeb 0
  check_and_cnt bo_umax_mul3_add1 1
  check_and_cnt bo_umax_mul3_overflow 2
  check_and_cnt bo_umax_add_boundary 1
  check_and_cnt bo_umax_add_overflow 2
  check_and_cnt bo_umax_udiv_urem 0
  check_and_cnt bo_umax_kl_to_kw_trunc 1
  check_and_cnt bo_extub_w 0
  check_and_cnt bo_extuh_w 0
  check_and_cnt bo_extub_l 0
  check_and_cnt bo_extuh_l 0
  check_and_cnt bo_extuw_l 0
  if [ "$QT" = "amd64_sysv" ]; then
    check_insn_cnt() {
      f="$1"; pat="$2"; want="$3"
      got=$(fn_asm "$TMP_DIR/bitopt.s" "$f" | grep -cE "$pat" || true)
      [ "$got" -eq "$want" ] || { echo "FAIL: $f: expected $want matching '$pat', got $got" >&2; fn_asm "$TMP_DIR/bitopt.s" "$f" >&2; exit 1; }
    }
    check_and_cnt bo_test_eq_7f_w 0
    check_insn_cnt bo_test_eq_7f_w '[[:space:]]testb[[:space:]]' 1
    check_and_cnt bo_test_ne_7f_l 0
    check_insn_cnt bo_test_ne_7f_l '[[:space:]]testb[[:space:]]' 1
    check_and_cnt bo_test_eq_80_w 0
    check_insn_cnt bo_test_eq_80_w '[[:space:]]testb[[:space:]]' 0
    check_insn_cnt bo_test_eq_80_w '[[:space:]]testl[[:space:]]' 1
    check_and_cnt bo_test_ne_ff_l 0
    check_insn_cnt bo_test_ne_ff_l '[[:space:]]testb[[:space:]]' 0
    check_insn_cnt bo_test_ne_ff_l '[[:space:]]testq[[:space:]]' 1
    check_and_cnt bo_test_eq_hi32_w 0
    check_insn_cnt bo_test_eq_hi32_w '[[:space:]]testl[[:space:]]' 1
    check_and_cnt bo_test_ne_neg32_l 0
    check_insn_cnt bo_test_ne_neg32_l '[[:space:]]testq[[:space:]]' 1
    check_and_cnt bo_test_bool_7f_w 0
    check_insn_cnt bo_test_bool_7f_w '[[:space:]]testb[[:space:]]' 1
    check_and_cnt bo_test_reg_mask_l 0
    check_insn_cnt bo_test_reg_mask_l '[[:space:]]testq[[:space:]]' 1
  fi
  "${CC:-cc}" -c "$TMP_DIR/bitopt.s" -o "$TMP_DIR/bitopt.o"
  "${CC:-cc}" -O1 "$HERE/bitopt_driver.c" "$TMP_DIR/bitopt.o" -o "$TMP_DIR/bitopt"
  "$TMP_DIR/bitopt" | grep -q '^BITOPT_OK$' || { echo "FAIL: bitopt results differ from C" >&2; "$TMP_DIR/bitopt" >&2; exit 1; }
  if [ -f "$TMP_DIR/bitopt.$QT.o" ]; then
    "${CC:-cc}" -O1 "$HERE/bitopt_driver.c" "$TMP_DIR/bitopt.$QT.o" -o "$TMP_DIR/bitopt_obj"
    "$TMP_DIR/bitopt_obj" | grep -q '^BITOPT_OK$' || { echo "FAIL: bitopt --obj results differ from C" >&2; "$TMP_DIR/bitopt_obj" >&2; exit 1; }
  fi
  echo "  9. QBE bitopt (Known-Bits + umax + Demanded-Bits + Oextu + Oxtest): 35 fixtures, 5 targets (text+--obj+-K), exact C match: OK"
else
  echo "  9. QBE bitopt skipped on $(uname -s) $(uname -m)"
fi

# 9b. `count_ones` on ARM64 is the QBE op `popcnt` (NEON `cnt`): the same four
#     instructions in the text and in every object writer; x86-64 has no
#     baseline `popcnt` and keeps the shift-and-add form.
cat > "$TMP_DIR/pop.pion" <<'EOF'
pub fn pop_w(x : UInt) -> Int { x.count_ones() }
pub fn pop_l(x : UInt64) -> Int { x.count_ones() }
pub fn main() -> Int { pop_w(5U) + pop_l(7UL) }
EOF
"$PIONC" build --release --target arm64 --emit-asm "$TMP_DIR/pop.arm64.s" "$TMP_DIR/pop.pion"
"$PIONC" build --release --target amd64_sysv --emit-asm "$TMP_DIR/pop.amd64.s" "$TMP_DIR/pop.pion"
grep -Eq 'addv[[:space:]]+b31, v31.8b' "$TMP_DIR/pop.arm64.s" || { echo "FAIL: arm64 count_ones is not NEON cnt" >&2; exit 1; }
! grep -q 'popcnt' "$TMP_DIR/pop.amd64.s" || { echo "FAIL: x86-64 count_ones needs popcnt" >&2; exit 1; }
if [ -x "$QBE" ]; then
  printf '%s\n' 'export function w $pw(w %x) {' '@start' '  %r =w popcnt %x' '  ret %r' '}' \
    'export function l $pl(l %x) {' '@start' '  %r =l popcnt %x' '  ret %r' '}' > "$TMP_DIR/pop.ssa"
  for bt in arm64 arm64_apple arm64_win; do
    "$QBE" -t "$bt" --obj -o "$TMP_DIR/pop.$bt.o" "$TMP_DIR/pop.ssa"
    python3 - "$TMP_DIR/pop.$bt.o" <<'EOF' || { echo "FAIL: $bt: popcnt encoding" >&2; exit 1; }
import struct, sys
b = open(sys.argv[1], "rb").read()
# fmov s31, w0 / fmov d31, x0; cnt v31.8b, v31.8b; addv b31, v31.8b; fmov w0, s31
for first in (0x1E27001F, 0x9E67001F):
    if b.count(struct.pack("<4I", first, 0x0E205BFF, 0x0E31BBFF, 0x1E2603E0)) != 1:
        sys.exit(1)
EOF
  done
fi
echo "  9b. count_ones: NEON cnt on ARM64 (text, ELF, Mach-O, COFF), no popcnt on x86-64: OK"

# 10. `Bool::to_int` / `to_uint64` (SPEC.md §4.2): 0 / 1 from every place a Bool
#     comes from, on Native and Wasm32, and no conditional jump in the machine
#     code of either architecture.
cat > "$TMP_DIR/bool_int.pion" <<'EOF'
struct Flags { ok : Bool, n : Int }
enum Msg { Flag(Bool), Other }
fn from_field(f : Flags) -> Int { f.ok.to_int() * 10 + f.n }
fn from_opt(o : Option[Bool]) -> Int { match o { Some(b) => b.to_int(), None => 7 } }
fn from_enum(m : Msg) -> Int { match m { Flag(b) => b.to_int(), Other => 7 } }
fn[T] same(x : T) -> T { x }
fn[T : Eq] eq_of(x : T, y : T) -> Bool { x == y }
fn ct_carry(a : UInt64, b : UInt64) -> UInt64 { (a + b < a).to_uint64() }
fn ct_held(a : UInt64, b : UInt64) -> Int {
  let lt = a < b
  let eq = a == b
  lt.to_int() + (!eq).to_int() * 2
}
fn ct_param(b : Bool) -> UInt64 { b.to_uint64() }
fn add4(a : FixedArray[UInt64], b : FixedArray[UInt64], out : FixedArray[UInt64]) -> UInt64 {
  let mut c = 0UL
  for i in 0..<4 {
    let x = a[i]
    let s = x + b[i]
    let t = s + c
    c = (s < x).to_uint64() | (t < s).to_uint64()
    out[i] = t
  }
  c
}
fn add4_bits(a : FixedArray[UInt64], b : FixedArray[UInt64], out : FixedArray[UInt64]) -> UInt64 {
  let mut c = 0UL
  for i in 0..<4 {
    let x = a[i]
    let y = b[i]
    let t = x + y + c
    c = ((x & y) | ((x | y) & t.lnot())) >> 63
    out[i] = t
  }
  c
}
pub fn main(w : World) -> Unit {
  let bits : Array[Bool] = [true, false]
  for b in bits {
    let held : Array[Option[Bool]] = [Some(b), None]
    io_println(w, "\{from_field(Flags::{ ok: b, n: 3 })} \{from_opt(held[0])} \{from_opt(held[1])} \{from_enum(Flag(b))} \{same(b).to_int()} \{eq_of(b, true).to_int()} \{ct_param(b)} \{(b && bits[0]).to_int()}")
  }
  let max = (0UL).lnot()
  let vals : Array[UInt64] = [0UL, 1UL, 9223372036854775807UL, 9223372036854775808UL, max]
  let mut s = ""
  for a in vals { for b in vals { s = s + "\{ct_carry(a, b)}\{ct_held(a, b)}" } }
  io_println(w, s)
  let mut bad = 0
  let o = FixedArray::make(4, 0UL)
  let p = FixedArray::make(4, 0UL)
  for i in 0..<625 {
    let a = FixedArray::makei(4, fn(k : Int) -> UInt64 { vals[(i / (if k == 0 { 1 } else { 5 * k * k })) % 5] })
    let b = FixedArray::makei(4, fn(k : Int) -> UInt64 { vals[(i / (125 / (k + 1)) + k) % 5] })
    if add4(a, b, o) != add4_bits(a, b, p) { bad = bad + 1 }
    for k in 0..<4 { if o[k] != p[k] { bad = bad + 1 } }
  }
  io_println(w, "bad=\{bad}")
}
EOF
printf '%s\n' "13 1 7 1 1 1 1 1" "3 0 7 0 0 0 0 0" "00030303030200030313020200031302020210130212121210" "bad=0" > "$TMP_DIR/bool_int.want"
for mode in --dev --release; do
  "$PIONC" build $mode -o "$TMP_DIR/bool_int" "$TMP_DIR/bool_int.pion"
  "$TMP_DIR/bool_int" > "$TMP_DIR/bool_int.$mode.txt"
done
if command -v node >/dev/null 2>&1; then
  "$PIONC" build --target wasm32 -o "$TMP_DIR/bool_int.wasm" "$TMP_DIR/bool_int.pion"
  node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/bool_int.wasm" > "$TMP_DIR/bool_int.--wasm.txt"
fi
for out in "$TMP_DIR"/bool_int.--*.txt; do diff -u "$TMP_DIR/bool_int.want" "$out"; done
for target in amd64_sysv arm64; do
  for mode in --dev --release; do
    "$PIONC" build $mode --target $target --emit-asm "$TMP_DIR/bool_int.s" "$TMP_DIR/bool_int.pion"
    for f in ct_carry ct_held ct_param; do
      fn_asm "$TMP_DIR/bool_int.s" "pion_fn_$f" > "$TMP_DIR/bool_fn.s"
      grep -q '[[:space:]]ret' "$TMP_DIR/bool_fn.s" || { echo "FAIL: $target $mode: no code for $f" >&2; exit 1; }
      if grep -E '[[:space:]](j[a-z]+|b\.?(eq|ne|cs|hs|cc|lo|mi|pl|vs|vc|hi|ls|ge|lt|gt|le)|cbn?z|tbn?z)[[:space:]]' "$TMP_DIR/bool_fn.s" >&2; then
        echo "FAIL: $target $mode: $f must not jump" >&2; exit 1
      fi
    done
  done
done
echo "  10. Bool::to_int / to_uint64: 0 / 1 from fields, payloads and generics, no jump on amd64 / arm64: OK"
echo "PASS: p85_ror_bitops"
