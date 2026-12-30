#!/bin/sh
# P116: byte-identical cold-bootstrap / Mach-O compile-speed changes (Opt-Track P;
# Lean: tests/lean/proofs/QbeColdBootstrapSpeedOpts.lean).
#   parse.c   one byte of lookahead instead of ungetc, reset per input; `s` / `d`
#             check for `_` before the float conversion;
#   live.c    filllive revisits a block only when a successor input changed;
#   util.c    bscopy / bsequal as memmove / memcmp;
#   ssa.c     philive: liveness projected onto the temporaries phiins queries;
#   rega.c    block snapshots copy the active bindings, entry registers in one
#             word (next to sinktablehomes);
#   arm64/macho.c  me_compute_gpr_out composes per-block keep / gen masks;
#   cli/unit_build.pion  the first unit of the largest batch is emitted on the main
#             thread before the workers start; source hashes stay serial.
# Verifies:
#   1. Lexer: gen_il.py fixtures (s / d words, s_ / d_ floats, names > 127
#      bytes, negative and extreme integers, data) and a two-file run whose
#      first file ends without a newline: a C driver checks every value on the
#      host through text assembly and, where QBE writes objects for the host,
#      through `--obj` (exact check counts, `bad 0`; the driver itself under
#      UBSan with alignment checks when available); `--obj-batch` objects equal
#      one `--obj` run per file; four rejected inputs give exit 1 and the exact
#      `qbe:file:line: unknown keyword ...` line.
#   2. Liveness / phi placement / register allocation: flow.ssa (redefined
#      temporaries, loop jtbl with a duplicate entry, dead redefinitions,
#      existing phis, 20 values across a call, argument-free calls, float
#      classes) against C references over 14673 inputs, text and `--obj`.
#   3. A checking QBE (mkcheck.py: the real sources plus in-process oracles,
#      built with ASan + UBSan when available, first report fatal) compiles
#      every input of this test (the fixtures, the p114 jump-table fixture and
#      the SSA of prog/ dev / release) for amd64_sysv, arm64_apple, arm64 and
#      amd64_win (text, plus `--obj` for amd64_sysv / arm64_apple): filllive ==
#      a full sweep for every block, every philive candidate bit == filllive,
#      me_compute_gpr_out == the instruction-by-instruction scan; all its
#      outputs equal out/qbe byte for byte, also with P116_FALLBACK=1 (phi
#      placement from the general liveness); every oracle ran (non-zero
#      counters) and `-d R` reports the same sunk spill homes (> 0).
#   4. Every text output above assembles for its target when clang can
#      assemble a lone `nop` for it.
#   5. prog/ (4-file package, the largest unit is a jump-table interpreter):
#      dev and --release with --jobs 1, 2, 4, 8, each from an empty CAS, give
#      the same CAS units (4 SSA + 4 objects, byte for byte) and, outside
#      Darwin (ld64 gives every link a new LC_UUID), the same binary, printing ref.py's
#      output; Wasm32 and ASan dev / --release print it too.
set -eu
. "$(dirname -- "$0")/../lib.sh"

PIONC="${1:?usage: run_e2e.sh <pionc>}"
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
DIR="$ROOT_DIR/tests/e2e/p116_qbe_compile_speed_parity"
QBE="${PION_QBE:-$ROOT_DIR/out/qbe}"
CC_BIN="${CC:-cc}"
TMP_DIR=$(mktemp -d)
FIX_DIR="$TMP_DIR"
trap 'rm -rf "$FIX_DIR"' EXIT
export PION_CACHE_DIR="$FIX_DIR/cas"
mkdir -p "$PION_CACHE_DIR" "$FIX_DIR/fix" "$FIX_DIR/cfg" "$FIX_DIR/pre"

if [ ! -x "$QBE" ]; then
  echo "FAIL: QBE binary not found at $QBE" >&2
  exit 1
fi
fail() {
  echo "FAIL: p116 $*" >&2
  exit 1
}

F="$FIX_DIR/fix"
PROG="$DIR/prog"
python3 -S -E "$DIR/gen_il.py" "$F"
python3 -S -E "$ROOT_DIR/tests/e2e/p114_qbe_jtbl_edge_spill/gen_cfg.py" "$FIX_DIR/cfg"
cp "$FIX_DIR/cfg/cfg.ssa" "$F/jtbl_cfg.ssa"
python3 -S -E "$DIR/ref.py" > "$FIX_DIR/prog.want"
[ "$(wc -l < "$FIX_DIR/prog.want" | tr -d ' ')" -eq 7 ] || fail "ref.py output has the wrong length"

HOST_S="$(uname -s)"
HOST_M="$(uname -m)"
OBJ=0
case "$HOST_S/$HOST_M" in
  Linux/x86_64|Linux/amd64) HT=amd64_sysv; OBJ=1 ;;
  Linux/aarch64|Linux/arm64) HT=arm64 ;;
  Darwin/arm64|Darwin/aarch64) HT=arm64_apple; OBJ=1 ;;
  *) HT="" ;;
esac

HOST_CHECKS=1
if [ "$HT" = arm64_apple ] && [ "${PION_OFFLOAD_ONLY:-0}" = 1 ]; then
  HOST_CHECKS=0
fi

HAVE_NODE=0
command -v node >/dev/null 2>&1 && HAVE_NODE=1

# Hoist many_phis.ssa generation so section 3 always sees it.
python3 -S -E - "$F" <<'PYEOF'
import os, sys
fdir = sys.argv[1]
lines = [
    "export function l $many_phis(l %n, l %seed) {",
    "@start",
]
N = 72
for k in range(N):
    lines.append(f"\t%init{k} =l add %seed, {k + 1}")
lines += [
    "\tjmp @loop",
    "@loop",
    "\t%i =l phi @start 0, @body %i1",
]
for k in range(N):
    lines.append(f"\t%v{k} =l phi @start %init{k}, @body %u{k}")
lines += [
    "\t%cond =w csltl %i, %n",
    "\tjnz %cond, @body, @done",
    "@body",
    "\t%i1 =l add %i, 1",
]
for k in range(N):
    nxt = (k + 1) % N
    lines.append(f"\t%u{k} =l add %v{k}, %v{nxt}")
lines += [
    "\tjmp @loop",
    "@done",
    "\t%acc0 =l copy %v0",
]
for k in range(1, N):
    lines.append(f"\t%acc{k} =l add %acc{k-1}, %v{k}")
lines += [
    f"\tret %acc{N-1}",
    "}",
]
open(os.path.join(fdir, "many_phis.ssa"), "w").write("\n".join(lines) + "\n")
PYEOF

# Hoist sanitizer probes and ASan runtime archive once before e2e_pair.
DRV_SAN=""
if [ "$HOST_CHECKS" = 1 ]; then
  if printf 'int main(void){return 0;}\n' | "$CC_BIN" -x c - -fsanitize=undefined,alignment -fno-sanitize-recover=all \
    -o "$FIX_DIR/drv_probe" 2>/dev/null && "$FIX_DIR/drv_probe"; then
    DRV_SAN="-fsanitize=undefined,alignment -fno-sanitize-recover=all"
  elif [ "${PION_REQUIRE_SANITIZERS:-0}" = 1 ]; then
    fail "needs UBSan for the C driver (PION_REQUIRE_SANITIZERS=1) but $CC_BIN cannot build one"
  fi
fi
ASAN=0
if printf 'int main(void){return 0;}\n' | "$CC_BIN" -x c - -fsanitize=address -o "$FIX_DIR/asan_probe" 2>/dev/null \
  && "$FIX_DIR/asan_probe"; then
  ASAN=1
elif [ "${PION_REQUIRE_SANITIZERS:-0}" = 1 ]; then
  fail "needs ASan (PION_REQUIRE_SANITIZERS=1) but $CC_BIN cannot build one"
else
  echo "NOTE: $CC_BIN -fsanitize=address unavailable; skipping p116 ASan checks"
fi
SAN_FLAGS=""
if [ "$ASAN" = 1 ] && printf 'int main(void){return 0;}\n' | "$CC_BIN" -x c - -fsanitize=address,undefined \
  -fno-sanitize-recover=all -o "$FIX_DIR/ubsan_probe" 2>/dev/null && "$FIX_DIR/ubsan_probe"; then
  SAN_FLAGS="-fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer"
elif [ "${PION_REQUIRE_SANITIZERS:-0}" = 1 ]; then
  fail "needs ASan+UBSan (PION_REQUIRE_SANITIZERS=1) but $CC_BIN cannot build one"
fi
usable_cpus() {
  if [ "$(uname -s)" = Darwin ]; then
    _n=$(/usr/sbin/sysctl -n hw.logicalcpu 2>/dev/null || echo 1)
  else
    _n=$(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo 1)
  fi
  if [ -r /sys/fs/cgroup/cpu.max ]; then
    _cg=$(awk 'NR==1 && $1 != "max" && $2 > 0 { q=int($1/$2); if (q<1) q=1; print q }' /sys/fs/cgroup/cpu.max 2>/dev/null || true)
    if [ -n "$_cg" ] && [ "$_cg" -lt "$_n" ] 2>/dev/null; then _n="$_cg"; fi
  fi
  case "$_n" in ""|*[!0-9]*) _n=1 ;; esac
  [ "$_n" -ge 1 ] || _n=1
  printf '%s\n' "$_n"
}

run_groups() {
  _rg_base="$1"
  shift
  _rg_cpus=$(usable_cpus)
  _rg_rc=0
  if [ "$_rg_cpus" -lt 2 ]; then
    for _rg_fn in "$@"; do
      (
        TMP_DIR="$_rg_base/g_$_rg_fn"
        mkdir -p "$TMP_DIR/cas"
        export PION_CACHE_DIR="$TMP_DIR/cas"
        "$_rg_fn"
      ) || _rg_rc=1
    done
    return "$_rg_rc"
  fi
  _rg_max=4
  [ "$_rg_cpus" -lt 4 ] && _rg_max=2
  _rg_pids=""
  _rg_n=0
  for _rg_fn in "$@"; do
    _rg_dir="$_rg_base/g_$_rg_fn"
    _rg_log="$_rg_base/g_$_rg_fn.log"
    mkdir -p "$_rg_dir/cas"
    (
      TMP_DIR="$_rg_dir"
      export PION_CACHE_DIR="$_rg_dir/cas"
      "$_rg_fn"
    ) > "$_rg_log" 2>&1 &
    _rg_pids="$_rg_pids $!"
    _rg_n=$((_rg_n + 1))
    if [ "$_rg_n" -ge "$_rg_max" ]; then
      for _rg_p in $_rg_pids; do
        wait "$_rg_p" || _rg_rc=1
      done
      _rg_pids=""
      _rg_n=0
    fi
  done
  for _rg_p in $_rg_pids; do
    wait "$_rg_p" || _rg_rc=1
  done
  for _rg_fn in "$@"; do
    cat "$_rg_base/g_$_rg_fn.log"
  done
  return "$_rg_rc"
}

build_asan_rt() {
  if [ "$HOST_CHECKS" = 1 ] && [ "$ASAN" = 1 ]; then
    PRE_ASAN="${PION_ASAN_RT_LIB:-${PION_RT_ASAN_LIB:-}}"
    PION_ASAN_RT_LIB="$PRE_ASAN" CC="$CC_BIN" sh "$ROOT_DIR/scripts/san-rt.sh" address "$FIX_DIR/libpionrt_asan.a"
  fi
}

check_prog() { # $1 label, $2 output
  if ! cmp -s "$FIX_DIR/prog.want" "$2"; then
    diff -u "$FIX_DIR/prog.want" "$2" >&2 || true
    fail "prog $1"
  fi
}
cas_digest() { # every SSA unit and object of a CAS: relative path, size, SHA-256
  python3 -S -E - "$1" "$E2E_DIR" <<'PYEOF'
import hashlib, os, sys
sys.path.insert(0, sys.argv[2])
sys.dont_write_bytecode = True
import unit_recs
root = sys.argv[1]
rows = [(n, len(b), hashlib.sha256(b).hexdigest()) for n, b in unit_recs.read(root).items() if n.endswith('.objs')]
n_man = len(rows)
for sub in ('ssa', 'obj'):
    for dp, _, fs in os.walk(os.path.join(root, sub)):
        for f in fs:
            if '.tmp.' in f:
                raise SystemExit(f"FAIL: p116 temporary file left in the CAS: {f}")
            p = os.path.join(dp, f)
            rows.append((os.path.relpath(p, root), os.path.getsize(p), hashlib.sha256(open(p, 'rb').read()).hexdigest()))
n_ssa = sum(r[0].startswith('ssa' + os.sep) for r in rows)
n_obj = sum(r[0].startswith('obj' + os.sep) and r[0].endswith('.o') for r in rows)
if n_ssa != 4 or n_obj != 4 or n_man != 4:
    raise SystemExit(f"FAIL: p116 CAS holds {[r[0] for r in rows]}, want 4 SSA units, 4 objects and 4 unit manifests")
for r in sorted(rows):
    print(*r)
PYEOF
}

run_prog_mode() {
  MODE="$1"
  FLAG=""
  [ "$MODE" = release ] && FLAG="--release"
  if [ "$HOST_CHECKS" = 0 ]; then
    "$PIONC" build $FLAG --emit-ssa "$F/prog_$MODE.ssa" -o "$TMP_DIR/prog_ssa_$MODE" "$PROG"
    return 0
  fi
  for J in 1 2 4 8; do
    rm -rf "$TMP_DIR/cas_j"
    mkdir -p "$TMP_DIR/cas_j"
    PION_KEEP_NATIVE_SSA=1 PION_CACHE_DIR="$TMP_DIR/cas_j" "$PIONC" build $FLAG --jobs "$J" -o "$TMP_DIR/prog_${MODE}_$J" "$PROG"
    N=$(find "$TMP_DIR/cas_j/ssa" -name '*.ssa' -type f | wc -l | tr -d ' ')
    [ "$N" -eq 4 ] || fail "prog $MODE --jobs $J: $N CAS SSA units, want 4"
    "$TMP_DIR/prog_${MODE}_$J" > "$TMP_DIR/prog_${MODE}_$J.out"
    check_prog "$MODE --jobs $J" "$TMP_DIR/prog_${MODE}_$J.out"
    cas_digest "$TMP_DIR/cas_j" > "$TMP_DIR/cas_${MODE}_$J.txt"
    cmp "$TMP_DIR/cas_${MODE}_1.txt" "$TMP_DIR/cas_${MODE}_$J.txt" || fail "prog $MODE: --jobs $J CAS units differ from --jobs 1"
    # Two ld64 links of the same objects differ (LC_UUID); ELF links are byte-stable.
    if [ "$HOST_S" != Darwin ]; then
      cmp "$TMP_DIR/prog_${MODE}_1" "$TMP_DIR/prog_${MODE}_$J" || fail "prog $MODE: --jobs $J binary differs from --jobs 1"
    fi
  done
  if [ "$HOST_S" != Darwin ]; then
    echo "p116 prog native $MODE: --jobs 1/2/4/8 identical binaries and CAS units (4 SSA + 4 objects + 4 manifests), output == ref.py"
  else
    echo "p116 prog native $MODE: --jobs 1/2/4/8 identical CAS units (4 SSA + 4 objects + 4 manifests), output == ref.py"
  fi
  "$PIONC" build $FLAG --emit-ssa "$F/prog_$MODE.ssa" -o "$TMP_DIR/prog_ssa_$MODE" "$PROG"
  "$TMP_DIR/prog_ssa_$MODE" > "$TMP_DIR/prog_ssa_$MODE.out"
  check_prog "$MODE --emit-ssa" "$TMP_DIR/prog_ssa_$MODE.out"
  grep -q '^[[:space:]]*jtbl ' "$F/prog_$MODE.ssa" || fail "prog $MODE SSA has no jtbl"
  if [ "$HAVE_NODE" = 1 ]; then
    "$PIONC" build $FLAG --target wasm32 -o "$TMP_DIR/prog_$MODE.wasm" "$PROG"
    node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/prog_$MODE.wasm" > "$TMP_DIR/prog_w$MODE.out"
    check_prog "wasm32 $MODE" "$TMP_DIR/prog_w$MODE.out"
    echo "p116 prog wasm32 $MODE: output == ref.py"
  else
    echo "NOTE: node unavailable; skipping p116 Wasm32 $MODE check"
  fi
}

run_prog_asan() {
  MODE="$1"
  FLAG=""
  [ "$MODE" = release ] && FLAG="--release"
  if [ "$HOST_CHECKS" = 1 ] && [ "$ASAN" = 1 ]; then
    "$PIONC" build $FLAG --emit-obj "$TMP_DIR/prog_$MODE.o" "$PROG"
    "$CC_BIN" -fsanitize=address "$TMP_DIR/prog_$MODE.o" "$FIX_DIR/libpionrt_asan.a" -lm -lpthread -o "$TMP_DIR/prog_${MODE}_asan"
    ASAN_OPTIONS=detect_leaks=0 "$TMP_DIR/prog_${MODE}_asan" > "$TMP_DIR/prog_${MODE}_asan.out"
    check_prog "ASan $MODE" "$TMP_DIR/prog_${MODE}_asan.out"
    echo "p116 prog ASan $MODE: output == ref.py"
  fi
}

build_checking_qbe() {
  python3 -S -E "$DIR/mkcheck.py" "$ROOT_DIR/vendor/qbe" "$FIX_DIR/cq"
  printf '#define Deftgt T_amd64_sysv\n' > "$FIX_DIR/cq/config.h"
  echo "p116 checking QBE sanitizers: ${SAN_FLAGS:-<none>}"
  if [ -n "$SAN_FLAGS" ] && [ -n "${PION_QBE_SAN_DIR:-}" ] && [ -d "$PION_QBE_SAN_DIR/obj" ]; then
    # mkcheck.py modifies only live.c, ssa.c and arm64/macho.c: compile those 3
    # and link with the prebuilt ASan+UBSan QBE objects for all other units.
    CQ_CC="$CC_BIN"
    [ -f "$PION_QBE_SAN_DIR/qbe.cc" ] && CQ_CC="$(cat "$PION_QBE_SAN_DIR/qbe.cc")"
    CQ_OBJS=""
    for O in "$PION_QBE_SAN_DIR"/obj/*.o; do
      case "$O" in
        */live.c.o|*/ssa.c.o|*/arm64_macho.c.o) continue ;;
      esac
      CQ_OBJS="$CQ_OBJS $O"
    done
    # The three compiles are independent: run them side by side (3 processes,
    # each waited for by its own PID; any failure fails the suite).
    CQ_PIDS=""
    for f in live.c ssa.c arm64/macho.c; do
      O="$FIX_DIR/cq/$(printf '%s' "$f" | tr / _).o"
      "$CQ_CC" -std=c99 -O0 -g -w $SAN_FLAGS -I "$PION_QBE_SAN_DIR" -I "$FIX_DIR/cq" -c "$FIX_DIR/cq/$f" -o "$O" &
      CQ_PIDS="$CQ_PIDS $!"
      CQ_OBJS="$CQ_OBJS $O"
    done
    CQ_RC=0
    for P in $CQ_PIDS; do wait "$P" || CQ_RC=1; done
    [ "$CQ_RC" = 0 ] || fail "checking QBE: a compile failed"
    "$CQ_CC" $SAN_FLAGS $CQ_OBJS -o "$FIX_DIR/cq/qbe"
  else
    python3 -S -E - "$CC_BIN" "$SAN_FLAGS" "$FIX_DIR/cq" <<'PYEOF'
import glob, os, subprocess, sys
from concurrent.futures import ThreadPoolExecutor
cc, san_str, cq = sys.argv[1:4]
san = san_str.split() if san_str else []
srcs = sorted(os.path.relpath(p, cq) for pat in ("*.c", "amd64/*.c", "arm64/*.c", "rv64/*.c")
              for p in glob.glob(os.path.join(cq, pat)))
jobs = min(os.cpu_count() or 1, 8)
def build(f):
    o = os.path.join(cq, f.replace("/", "_") + ".o")
    r = subprocess.run([cc, "-std=c99", "-O0", "-g", "-w", *san, "-I", cq, "-c", os.path.join(cq, f), "-o", o])
    if r.returncode != 0:
        raise SystemExit(1)
    return o
with ThreadPoolExecutor(max_workers=jobs) as pool:
    objs = list(pool.map(build, srcs))
r = subprocess.run([cc, *san, *objs, "-o", os.path.join(cq, "qbe")])
if r.returncode != 0:
    raise SystemExit(1)
PYEOF
  fi
}

p116_group_a() {
  if [ "$HOST_CHECKS" = 1 ]; then
    # 1a. Rejected inputs: exit status 1 and exactly one diagnostic line.
    NERR=0
    while IFS="$(printf '\t')" read -r name want; do
      [ -n "$name" ] || continue
      set +e
      (cd "$F" && "$QBE" -o /dev/null "$name") > "$TMP_DIR/err.out" 2> "$TMP_DIR/err.txt"
      rc=$?
      set -e
      [ "$rc" -eq 1 ] || fail "$name: exit $rc, want 1"
      [ ! -s "$TMP_DIR/err.out" ] || fail "$name: unexpected stdout"
      printf '%s\n' "$want" > "$TMP_DIR/err.want"
      if ! cmp -s "$TMP_DIR/err.want" "$TMP_DIR/err.txt"; then
        diff -u "$TMP_DIR/err.want" "$TMP_DIR/err.txt" >&2 || true
        fail "$name: wrong diagnostic"
      fi
      NERR=$((NERR + 1))
    done < "$F/err_expect.txt"
    [ "$NERR" -eq 4 ] || fail "checked $NERR rejected inputs, want 4"
    echo "p116 lexer: 4 rejected inputs, exact diagnostics"

    # 1b. --obj-batch == one --obj run per file (the lookahead is per input).
    for T in amd64_sysv arm64_apple; do
      "$QBE" -t "$T" --obj-batch "$F/lexa.ssa" "$TMP_DIR/ba_$T.o" "$F/lexb.ssa" "$TMP_DIR/bb_$T.o" "$F/lex.ssa" "$TMP_DIR/bl_$T.o"
      "$QBE" -t "$T" --obj -o "$TMP_DIR/sa_$T.o" "$F/lexa.ssa"
      "$QBE" -t "$T" --obj -o "$TMP_DIR/sb_$T.o" "$F/lexb.ssa"
      "$QBE" -t "$T" --obj -o "$TMP_DIR/sl_$T.o" "$F/lex.ssa"
      for x in a b l; do
        cmp "$TMP_DIR/b${x}_$T.o" "$TMP_DIR/s${x}_$T.o" || fail "$T --obj-batch object $x differs from --obj"
      done
    done
    echo "p116 lexer: --obj-batch == per-file --obj (amd64_sysv, arm64_apple)"

    # 1b2. Adjacent / whitespace float literals, pipe streaming, and loadopt rollback tmp-relocation alias parity.
    python3 -S -E - "$QBE" "$TMP_DIR" "$HOST_S" <<'PYEOF'
import os, select, subprocess, sys, time

qbe, tmp, host_s = sys.argv[1], sys.argv[2], sys.argv[3]

# Adjacent and whitespace-separated float literals (match legacy fscanf boundaries)
flt_cases = [
    ("data $tbl = { d d_0.5d_0.25 }\n", ["4602678819172646912", "4598175219545276416"]),
    ("data $tbl = { s s_2s_3 }\n", ["1073741824", "1077936128"]),
    ("data $tbl = { d d_0x1.9p3d_0.25 }\n", ["4623226492472524800", "4598175219545276416"]),
    ("export function d $f() {\n@start\n\tret d_ 1.25\n}\n", ["4608308318706860032"]),
]
for idx, (src, expects) in enumerate(flt_cases):
    p = os.path.join(tmp, f"flt_edge_{idx}.ssa")
    open(p, "w").write(src)
    r = subprocess.run([qbe, "-t", "amd64_sysv", p], capture_output=True, text=True)
    if r.returncode != 0:
        raise SystemExit(f"FAIL: p116 float edge {idx} exit {r.returncode}: {r.stderr}")
    for want in expects:
        if want not in r.stdout:
            raise SystemExit(f"FAIL: p116 float edge {idx} missing {want} in:\n{r.stdout}")

# Speculative loadopt rollback that grows fn->tmp must keep Alias.slot valid for coalesce()
alias_lines = [
    "export function w $f(w %x, l %p) {",
    "@start",
    "\t%a =l alloc8 8",
    "\t%q =l add %a, 4",
    "\tstorew 673, %q",
]
for k in range(59):
    alias_lines.append(f"\t%pad{k} =w add %x, {k + 1}")
alias_lines += [
    "\tjnz %x, @a, @b",
    "@a",
    "\tcall $g()",
    "\tjmp @join",
    "@b",
    "\tcall $h()",
    "\tjmp @join",
    "@join",
    "\t%r =w loadw %p",
    "\tret %r",
    "}",
]
alias_p = os.path.join(tmp, "alias_rollback.ssa")
open(alias_p, "w").write("\n".join(alias_lines) + "\n")
for tgt in ("amd64_sysv", "arm64_apple", "arm64", "amd64_win", "arm64_win"):
    r = subprocess.run([qbe, "-t", tgt, alias_p], capture_output=True, text=True)
    if r.returncode != 0:
        raise SystemExit(f"FAIL: p116 alias_rollback {tgt} exit {r.returncode}: {r.stderr}")
    if "673" in r.stdout:
        raise SystemExit(f"FAIL: p116 alias_rollback {tgt}: dead store 673 not eliminated by coalesce:\n{r.stdout}")

# Streaming pipe input on POSIX: qbe -d P - must flush parsed function before EOF
if host_s in ("Linux", "Darwin"):
    proc = subprocess.Popen(
        [qbe, "-t", "amd64_sysv", "-d", "P", "-o", "/dev/null", "-"],
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
    )
    try:
        proc.stdin.write(b"export function w $pipe_fn() {\n@start\n\tret 7\n}\n")
        proc.stdin.flush()
        buf = b""
        deadline = time.monotonic() + 2.0
        while b"$pipe_fn" not in buf:
            rem = deadline - time.monotonic()
            if rem <= 0:
                proc.kill()
                raise SystemExit(f"FAIL: p116 pipe streaming: qbe -d P - stalled before $pipe_fn (got {buf!r})")
            ready, _, _ = select.select([proc.stderr], [], [], rem)
            if not ready:
                proc.kill()
                raise SystemExit(f"FAIL: p116 pipe streaming: timeout waiting for $pipe_fn (got {buf!r})")
            chunk = os.read(proc.stderr.fileno(), 4096)
            if not chunk:
                break
            buf += chunk
        if b"$pipe_fn" not in buf:
            proc.kill()
            raise SystemExit(f"FAIL: p116 pipe streaming: unexpected early stderr {buf!r}")
        proc.stdin.close()
        rc = proc.wait(timeout=5)
        if rc != 0:
            raise SystemExit(f"FAIL: p116 pipe streaming exit {rc}")
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait()

print("p116 extra: adjacent/ws floats, loadopt tmp-reloc alias parity (5 targets), pipe streaming OK")
PYEOF

    # 1b3. >64 live phis on a loop header (union_succ_in fallback) + -d L/-d S/-d R smoke across 5 targets.
    python3 -S -E - "$QBE" "$F/many_phis.ssa" "$TMP_DIR" <<'PYEOF'
import os, subprocess, sys
qbe, p, tmp = sys.argv[1:4]
for tgt in ("amd64_sysv", "arm64_apple", "arm64", "amd64_win", "arm64_win"):
    r = subprocess.run([qbe, "-t", tgt, "--obj", p, "-o", os.path.join(tmp, f"mp_{tgt}.o")],
                       capture_output=True, text=True)
    if r.returncode != 0:
        raise SystemExit(f"FAIL: p116 many_phis --obj {tgt} exit {r.returncode}: {r.stderr}")
for flag in ("L", "S", "R"):
    r = subprocess.run([qbe, "-t", "amd64_sysv", "-d", flag, "-o", "/dev/null", p],
                       capture_output=True, text=True)
    if r.returncode != 0 or not r.stderr.strip():
        raise SystemExit(f"FAIL: p116 many_phis -d {flag} exit {r.returncode}: {r.stderr}")
print("p116 many_phis: 72 live loop phis (5 --obj targets + -d L/S/R) OK")
PYEOF

    # 1c + 2. Host execution against the C references.
    EXPECT_RUN="lex 40
multifile 59
flow 14673
total 14772 bad 0"
    echo "p116 C driver sanitizers: ${DRV_SAN:-<none>}"
    host_run() { # $1 label, then objects / assembly files
      label=$1
      shift
      "$CC_BIN" -O1 -ffp-contract=off $DRV_SAN "$TMP_DIR/check.o" "$@" -o "$TMP_DIR/check_$label"
      UBSAN_OPTIONS=halt_on_error=1:print_stacktrace=1 "$TMP_DIR/check_$label" > "$TMP_DIR/check_$label.out" || {
        cat "$TMP_DIR/check_$label.out" >&2
        fail "host $label: C driver reported failures"
      }
      printf '%s\n' "$EXPECT_RUN" > "$TMP_DIR/check.want"
      if ! cmp -s "$TMP_DIR/check.want" "$TMP_DIR/check_$label.out"; then
        diff -u "$TMP_DIR/check.want" "$TMP_DIR/check_$label.out" >&2 || true
        fail "host $label: unexpected driver output"
      fi
      echo "p116 host $label: 14772 checks, bad 0"
    }
    if [ -n "$HT" ]; then
      "$CC_BIN" -O1 -ffp-contract=off $DRV_SAN -c "$F/check.c" -o "$TMP_DIR/check.o"
      "$QBE" -t "$HT" -o "$FIX_DIR/pre/h_lex.s" "$F/lex.ssa"
      (cd "$F" && "$QBE" -t "$HT" -o "$TMP_DIR/h_mf.s" lexa.ssa lexb.ssa)
      "$QBE" -t "$HT" -o "$FIX_DIR/pre/h_flow.s" "$F/flow.ssa"
      host_run text "$FIX_DIR/pre/h_lex.s" "$TMP_DIR/h_mf.s" "$FIX_DIR/pre/h_flow.s"
      if [ "$OBJ" = 1 ]; then
        "$QBE" -t "$HT" --obj -o "$FIX_DIR/pre/h_lex.o" "$F/lex.ssa"
        (cd "$F" && "$QBE" -t "$HT" --obj -o "$TMP_DIR/h_mf.o" lexa.ssa lexb.ssa)
        "$QBE" -t "$HT" --obj -o "$FIX_DIR/pre/h_flow.o" "$F/flow.ssa"
        host_run obj "$FIX_DIR/pre/h_lex.o" "$TMP_DIR/h_mf.o" "$FIX_DIR/pre/h_flow.o"
      else
        echo "NOTE: no direct object route on $HOST_S/$HOST_M; text assembly only"
      fi
    else
      echo "NOTE: no QBE target for $HOST_S/$HOST_M; skipping host execution"
    fi
  fi
}

p116_group_a_and_dev() {
  p116_group_a
  run_prog_mode dev
}

p116_rel_main() {
  run_prog_mode release
}

p116_group_cq() {
  build_checking_qbe
}

p116_asan_both() {
  run_prog_asan dev
  run_prog_asan release
}

mkdir -p "$FIX_DIR/p1"
run_groups "$FIX_DIR/p1" p116_group_a_and_dev p116_rel_main p116_group_cq build_asan_rt

# 3. The checking QBE's non-Apple target replays are host independent.
# Keep the complete Mach-O oracle, both liveness paths, and the system
# clang assembly checks for *every* target on the macOS merge path.
TARGETS="amd64_sysv arm64_apple arm64 amd64_win"
CHECK_TARGETS="$TARGETS"
EXPECTED=36  # 6 inputs x (4 text + 2 object routes)
if [ "$HOST_CHECKS" = 0 ]; then
  CHECK_TARGETS="amd64_sysv arm64 amd64_win"
  EXPECTED=24  # 6 inputs x (3 text + 1 object route)
elif [ "$HT" = arm64_apple ] && [ "${PION_P116_ALL:-0}" != 1 ]; then
  CHECK_TARGETS=arm64_apple
  EXPECTED=12  # 6 inputs x (Apple text + object)
fi
INPUTS="lex.ssa flow.ssa jtbl_cfg.ssa prog_dev.ssa prog_release.ssa many_phis.ssa"
CQ="$FIX_DIR/cq/qbe"

p116_sec3() {
  export ASAN_OPTIONS="detect_leaks=0:halt_on_error=1:detect_stack_use_after_return=0:fast_unwind_on_malloc=0:quarantine_size_mb=16"
  export UBSAN_OPTIONS="halt_on_error=1:print_stacktrace=1"
  STATS="$TMP_DIR/stats.txt"
  : > "$STATS"
  python3 -S -E - "$QBE" "$CQ" "$F" "$TMP_DIR" "$FIX_DIR/pre" "$STATS" "$EXPECTED" "$HT" "$OBJ" "$HOST_CHECKS" "$CHECK_TARGETS" "$INPUTS" <<'PYEOF'
import os, re, subprocess, sys
from concurrent.futures import ThreadPoolExecutor

qbe, cq, fdir, tmp, pre_dir, stats_path, expected_s, ht, obj_s, host_checks_s, targets_s, inputs_s = sys.argv[1:13]
expected = int(expected_s)
has_obj = obj_s == "1"
host_checks = host_checks_s == "1"
targets = targets_s.split()
inputs = inputs_s.split()

# Reuse host text/object reference outputs already emitted in sections 1c/2.
pre_emitted = {}
if host_checks and ht:
    for stem in ("lex", "flow"):
        s_ref = os.path.join(pre_dir, f"h_{stem}.s")
        if os.path.isfile(s_ref):
            pre_emitted[(ht, f"{stem}.ssa", False)] = s_ref
        if has_obj:
            o_ref = os.path.join(pre_dir, f"h_{stem}.o")
            if os.path.isfile(o_ref):
                pre_emitted[(ht, f"{stem}.ssa", True)] = o_ref

tasks = []
idx = 0
for t in targets:
    for inp in inputs:
        tasks.append(("cmp", idx, t, inp, False))
        idx += 1
        if t in ("amd64_sysv", "arm64_apple"):
            tasks.append(("cmp", idx, t, inp, True))
            idx += 1
    tasks.append(("dr", idx, t, "jtbl_cfg.ssa", False))
    idx += 1

cmp_count = sum(1 for x in tasks if x[0] == "cmp")
if cmp_count != expected:
    raise SystemExit(f"FAIL: p116 compared {cmp_count} outputs, want {expected}")

try:
    usable = len(os.sched_getaffinity(0))
except AttributeError:
    usable = os.cpu_count() or 1
jobs = min(usable, 4)

def run_task(item):
    kind, i, t, inp, is_obj = item
    in_path = os.path.join(fdir, inp)
    if kind == "dr":
        r1 = subprocess.run([qbe, "-t", t, "-d", "R", "-o", "/dev/null", in_path], capture_output=True, text=True)
        if r1.returncode != 0:
            raise SystemExit(f"FAIL: p116 out/qbe -d R {t} exited {r1.returncode}")
        r2 = subprocess.run([cq, "-t", t, "-d", "R", "-o", "/dev/null", in_path], capture_output=True, text=True)
        if r2.returncode != 0:
            sys.stderr.write(r2.stderr)
            raise SystemExit(f"FAIL: p116 checking QBE -d R {t} exited {r2.returncode}")
        if r1.stderr != r2.stderr:
            raise SystemExit(f"FAIL: p116 {t}: -d R dumps differ")
        sunk = sum(int(m) for m in re.findall(r"sunk homes: (\d+)", r1.stderr))
        if sunk <= 0:
            raise SystemExit(f"FAIL: p116 {t}: jtbl fixture sinks no spill home")
        return ("dr", t, sunk)

    stem = inp[:-4] if inp.endswith(".ssa") else inp
    ext = "o" if is_obj else "s"
    opts = ["-t", t, "--obj"] if is_obj else ["-t", t]
    r_out = os.path.join(tmp, f"r_{stem}_{t}.{ext}")
    c_out = os.path.join(tmp, f"c_{stem}_{t}.{ext}")
    g_out = os.path.join(tmp, f"g_{stem}_{t}.{ext}")
    stat_file = os.path.join(tmp, f"stat_{i}.txt")

    reuse = pre_emitted.get((t, inp, is_obj))
    if reuse is not None:
        if not is_obj and not os.path.exists(r_out):
            os.link(reuse, r_out)
        ref_path = reuse
    else:
        r0 = subprocess.run([qbe, *opts, "-o", r_out, in_path])
        if r0.returncode != 0:
            raise SystemExit(f"FAIL: p116 out/qbe {t} {inp} ({ext}) exited {r0.returncode}")
        ref_path = r_out

    env_c = dict(os.environ, P116_STATS=stat_file)
    r1 = subprocess.run([cq, *opts, "-o", c_out, in_path], env=env_c, capture_output=True, text=True)
    if r1.returncode != 0:
        sys.stderr.write(r1.stderr)
        raise SystemExit(f"FAIL: p116 checking QBE {t} {inp}")
    if r1.stderr:
        sys.stderr.write(r1.stderr)
        raise SystemExit(f"FAIL: p116 checking QBE {t} {inp} wrote diagnostics")

    env_g = dict(os.environ, P116_FALLBACK="1")
    r2 = subprocess.run([cq, *opts, "-o", g_out, in_path], env=env_g, capture_output=True, text=True)
    if r2.returncode != 0:
        sys.stderr.write(r2.stderr)
        raise SystemExit(f"FAIL: p116 general-liveness QBE {t} {inp}")

    rb = open(ref_path, "rb").read()
    if rb != open(c_out, "rb").read():
        raise SystemExit(f"FAIL: p116 {t} {inp}: checking QBE {'--obj' if is_obj else 'text'} differs from out/qbe")
    if rb != open(g_out, "rb").read():
        raise SystemExit(f"FAIL: p116 {t} {inp}: general-liveness {'--obj' if is_obj else 'text'} differs")
    return ("cmp", i, open(stat_file, "r").read())

with ThreadPoolExecutor(max_workers=jobs) as pool:
    results = list(pool.map(run_task, tasks))

sunk_by_t = {}
stat_chunks = []
for res in results:
    if res[0] == "dr":
        sunk_by_t[res[1]] = res[2]
    else:
        stat_chunks.append((res[1], res[2]))
stat_chunks.sort(key=lambda x: x[0])
with open(stats_path, "w") as sf:
    for _, chunk in stat_chunks:
        sf.write(chunk)
for t in targets:
    print(f"p116 checking QBE {t}: outputs == out/qbe (also with general phi liveness), sunk homes {sunk_by_t[t]}")
PYEOF
  python3 -S -E - "$STATS" "$EXPECTED" "$CHECK_TARGETS" <<'PYEOF'
import sys
tot = {}
lines = [ln.split() for ln in open(sys.argv[1]).read().split('\n') if ln.strip()]
if len(lines) != int(sys.argv[2]):
    raise SystemExit(f"FAIL: p116 {len(lines)} checking QBE stat lines, want {sys.argv[2]}")
for ln in lines:
    if len(ln) != 18:
        raise SystemExit(f"FAIL: p116 malformed stat line {ln}")
    for k, v in zip(ln[0::2], ln[1::2]):
        tot[k] = tot.get(k, 0) + int(v)
need = ['live_calls', 'live_blocks', 'live_skips', 'phi_fns', 'phi_cands', 'phi_bits']
# Only arm64/macho.c increments these counters. The daily non-Apple
# replay must leave both at zero, whereas the merge and full runs exercise both.
gpr = ['gpr_fns', 'gpr_blocks']
if 'arm64_apple' in sys.argv[3].split():
    need += gpr
elif any(tot.get(k) != 0 for k in gpr):
    raise SystemExit(f"FAIL: p116 unexpected Mach-O counters in non-Apple replay: {tot}")
zero = [k for k in need if tot.get(k, 0) <= 0]
if zero or tot.get('phi_general', -1) != 0:
    raise SystemExit(f"FAIL: p116 checking QBE counters {tot}: {zero} must be > 0, phi_general must be 0")
print("p116 oracles: " + ", ".join(f"{k} {tot[k]}" for k in need + ['phi_general']))
PYEOF
}

p116_sec4() {
  # 4. Text outputs assemble for every target clang can assemble for.
  printf '\t.text\n\tnop\n' > "$TMP_DIR/probe.s"
  python3 -S -E - "$QBE" "$F" "$TMP_DIR" "$FIX_DIR/pre" "$CHECK_TARGETS" "$TARGETS" "$INPUTS" "$HT" <<'PYEOF'
import os, shutil, subprocess, sys
from concurrent.futures import ThreadPoolExecutor

qbe, fdir, tmp, pre_dir, check_targets_s, targets_s, inputs_s, ht = sys.argv[1:9]
targets = targets_s.split()
inputs = inputs_s.split()
triples = {
    "amd64_sysv": "x86_64-linux-gnu",
    "arm64_apple": "arm64-apple-macos12",
    "arm64": "aarch64-linux-gnu",
    "amd64_win": "x86_64-w64-windows-gnu",
}
clang = shutil.which("clang")
supported = []
for t in targets:
    tr = triples[t]
    if clang and subprocess.run([clang, f"--target={tr}", "-c", os.path.join(tmp, "probe.s"),
                                 "-o", os.path.join(tmp, f"probe_{t}.o")],
                                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0:
        supported.append((t, tr))
    else:
        print(f"NOTE: no clang assembler for {tr}; skipping {t} assembly")

asm_tasks = [(t, tr, inp) for t, tr in supported for inp in inputs]
try:
    usable = len(os.sched_getaffinity(0))
except AttributeError:
    usable = os.cpu_count() or 1
jobs = min(usable, 4)

def asm_one(item):
    t, tr, inp = item
    stem = inp[:-4] if inp.endswith(".ssa") else inp
    s_path = os.path.join(tmp, f"r_{stem}_{t}.s")
    if not os.path.isfile(s_path):
        pre_s = os.path.join(pre_dir, f"h_{stem}.s") if t == ht and stem in ("lex", "flow") else ""
        if pre_s and os.path.isfile(pre_s):
            s_path = pre_s
        else:
            r0 = subprocess.run([qbe, "-t", t, "-o", s_path, os.path.join(fdir, inp)])
            if r0.returncode != 0:
                raise SystemExit(f"FAIL: p116 {t} {inp}: qbe emit failed")
    o_path = os.path.join(tmp, f"a_{stem}_{t}.o")
    r = subprocess.run([clang, f"--target={tr}", "-c", s_path, "-o", o_path])
    if r.returncode != 0:
        raise SystemExit(f"FAIL: p116 {t} {inp}: clang --target={tr} cannot assemble")

if asm_tasks:
    with ThreadPoolExecutor(max_workers=jobs) as pool:
        list(pool.map(asm_one, asm_tasks))
for t, tr in supported:
    print(f"p116 {t} text assembles with clang --target={tr}")
print(f"p116 assembled {len(asm_tasks)} text outputs")
PYEOF
}

mkdir -p "$FIX_DIR/p2"
if [ "$HOST_CHECKS" = 1 ]; then
  run_groups "$FIX_DIR/p2" p116_sec3 p116_sec4 p116_asan_both
else
  TMP_DIR="$FIX_DIR/p2"
  p116_sec3
fi

echo "PASS: p116_qbe_compile_speed_parity"
