#!/bin/sh
# P118: amd64 jump-table selectors in the dispatch scratch register and
# widened-word comparison folding (Opt-Track R;
# Lean: tests/lean/proofs/QbeJtblIdxAndWideCmp.lean).
#   spill.c / rega.c   a selector dead on every successor lives in T.jtblidx
#             (%r10) up to the dispatch instead of competing with live-outs;
#   amd64/emit.c / elf.c   the `movl` that zero-extends the selector is dropped
#             only when a 32-bit write in the block proves it
#             (`amd64_table_word`), and the table is indexed directly;
#   copy.c    `widecmp`: csgel / csgtl / cslel / csltl of extsw / extuw (plus an
#             optional 32-bit offset) against a constant, when both ends of the
#             interval agree.
# Verifies:
#   1. gen_il.py jtbl.ssa (30 selector definitions x {dead, live on the
#      successors}, two with 16 other live values and one whose compare register
#      first holds another zero-extended value; duplicate entries,
#      default, dirty high halves such as 0xdeadbeef00000002): the dispatch
#      form and entry count of every table in amd64_sysv text and ELF `--obj`
#      (identical registers, normalization and self-copies) and in amd64_win
#      text (check_dispatch.py; the checker rejects dropped / added / misplaced
#      normalizations, a wrong entry count, a live selector in %r10 and broken
#      ELF table, branch or compare bytes).
#      bounds.ssa: 432 comparisons, `-d G` folds exactly the constant ones and
#      returns or branches on every kept one (relation, operand and limit
#      checked by check_gvn.py; tampered dumps are rejected; four targets). A C
#      driver with independent oracles runs both files on the host through text
#      assembly and `--obj`, exact check counts, `bad 0` (the driver under UBSan
#      with alignment checks).
#   2. The p114 loop jump tables: sunk spill homes coexist with `%r10`
#      selectors, C reference differential (133172 inputs, text and `--obj`).
#   3. bytecode_vm and fannkuchredux dev / --release print the C program's
#      output; the amd64 `run_vm` dispatch indexes the table by %r10 without
#      normalization; fannkuchredux loses its widened `<= 2147483648` tests.
#   4. An ASan + UBSan QBE (first report fatal) replays every QBE input above
#      for four targets (text, plus `--obj` for amd64_sysv / arm64_apple) with
#      output equal to out/qbe byte for byte.
set -eu

. "$(dirname -- "$0")/../lib.sh"

PIONC="${1:?usage: run_e2e.sh <pionc>}"
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
DIR="$ROOT_DIR/tests/e2e/p118_qbe_jtbl_idx_and_widecmp"
P114="$ROOT_DIR/tests/e2e/p114_qbe_jtbl_edge_spill"
QBE="${PION_QBE:-$ROOT_DIR/out/qbe}"
CC_BIN="${CC:-cc}"
FIX_DIR=$(mktemp -d)
_P118_PIDS=""
cleanup_p118() {
  _rc=$?
  for _p in $_P118_PIDS; do
    kill "$_p" >/dev/null 2>&1 || true
  done
  for _p in $_P118_PIDS; do
    wait "$_p" >/dev/null 2>&1 || true
  done
  rm -rf "$FIX_DIR"
  exit "$_rc"
}
trap cleanup_p118 EXIT
trap 'exit 1' HUP INT TERM
TMP_DIR="$FIX_DIR"
export PION_CACHE_DIR="$FIX_DIR/cas"
mkdir -p "$PION_CACHE_DIR" "$FIX_DIR/pre"
fail() {
  echo "FAIL: p118 $*" >&2
  exit 1
}
[ -x "$QBE" ] || fail "QBE binary not found at $QBE"

F="$FIX_DIR/fix"
CFG_DIR="$FIX_DIR/cfg"
PRE_DIR="$FIX_DIR/pre"
mkdir -p "$CFG_DIR"
python3 -S -E "$DIR/gen_il.py" "$F"
[ "$(wc -l < "$F/jtbl_expect.txt" | tr -d ' ')" -eq 63 ] || fail "jtbl_expect.txt length"
[ "$(wc -l < "$F/bounds_expect.txt" | tr -d ' ')" -eq 432 ] || fail "bounds_expect.txt length"
python3 -S -E "$P114/gen_cfg.py" "$CFG_DIR"

HOST_S="$(uname -s)"
HOST_M="$(uname -m)"
OBJ=0
case "$HOST_S/$HOST_M" in
  Linux/x86_64|Linux/amd64) HT=amd64_sysv; OBJ=1 ;;
  Linux/aarch64|Linux/arm64) HT=arm64 ;;
  Darwin/arm64|Darwin/aarch64) HT=arm64_apple; OBJ=1 ;;
  *) HT="" ;;
esac

# The usual toolchains of these hosts have an x86-64 objdump (cross-check).
case "$HOST_S/$HOST_M" in
  Linux/x86_64|Linux/amd64|Darwin/*) export P118_OBJDUMP=1 ;;
esac

# macOS ARM64 runs only the host sections (1c, 2, 3: arm64_apple text through
# the system assembler and `--obj`, executed natively). 1a, 1b and 4 read QBE
# text, object and dump output for fixed targets, the same on every host, and
# run on Linux. PION_P118_ALL=1 runs them on macOS too.
CROSS=1
HOST_CHECKS=1
if [ "$HOST_S/$HOST_M" = "Darwin/arm64" ]; then
  if [ "${PION_OFFLOAD_ONLY:-0}" = 1 ]; then
    HOST_CHECKS=0
  elif [ "${PION_P118_ALL:-0}" != 1 ]; then
    CROSS=0
  fi
fi
p118_cross_1ab() {
if [ "$CROSS" = 1 ]; then

# 1a. Dispatch forms: amd64_sysv text == --obj, amd64_win text.
"$QBE" -t amd64_sysv -o "$PRE_DIR/jt.s" "$F/jtbl.ssa" &
_p_jt_s=$!
"$QBE" -t amd64_sysv --obj -o "$PRE_DIR/jt.o" "$F/jtbl.ssa" &
_p_jt_o=$!
"$QBE" -t amd64_win -o "$PRE_DIR/jt_win.s" "$F/jtbl.ssa" &
_p_jt_w=$!
wait "$_p_jt_s"
wait "$_p_jt_o"
wait "$_p_jt_w"
# Positive checks, checker mutation rejections, and instruction-boundary checks in one Python process.
python3 -S -EB - "$DIR" "$F/jtbl_expect.txt" "$PRE_DIR/jt.s" "$PRE_DIR/jt.o" "$PRE_DIR/jt_win.s" "$FIX_DIR" <<'PYEOF'
import re, sys
directory, expect_path, jt_s, jt_o, jt_win_s, out = sys.argv[1:7]
sys.path.insert(0, directory)
import check_dispatch

def run_main(argv):
    old_argv = sys.argv
    check_dispatch.objdump_used = False
    sys.argv = ["check_dispatch.py", *argv]
    try:
        check_dispatch.main()
    finally:
        sys.argv = old_argv

def reject(label, want, argv):
    try:
        run_main(argv)
    except SystemExit as exc:
        msg = str(exc)
        if not msg.startswith("FAIL: p118 ") or want not in msg:
            raise SystemExit(f"FAIL: p118 mutation {label}: rejected for another reason: {msg}")
        return
    raise SystemExit(f"FAIL: p118 checker accepts mutation {label}")

run_main([expect_path, "both", jt_s, jt_o])
run_main([expect_path, "asm", jt_win_s])

text, win = open(jt_s).read(), open(jt_win_s).read()
def fn(name, text=text):
    m = re.search(r'^' + name + r':\n.*?/\* end function ' + name + r' \*/', text, re.M | re.S)
    return m.start(), m.end()
def sub(name, a, b, text=text):
    s, e = fn(name, text)
    body = text[s:e]
    if body.count(a) != 1:
        raise SystemExit(f'FAIL: p118 mutation {name}: {a!r} found {body.count(a)} times')
    return text[:s] + body.replace(a, b) + text[e:]
norm = '\tmovl %r10d, %r10d\n'
load = '\tmovslq (%r11,%r10,4), %r10\n'
muts = [sub('d_arg_0', norm, ''), sub('d_opaque_0', norm, ''), sub('d_add_0', load, norm + load),
        sub('d_loaduw_0', load, '\tmovslq (%r11,%rax,4), %r10\n')]
s, e = fn('d_add_1')
m = re.search(r'\tcmpl \$8, %(\w+)\n(?:.*\n){2}\tmovslq \(%r11,%(\w+),4\)', text[s:e])
body = text[s:e].replace(f'cmpl $8, %{m[1]}', 'cmpl $8, %r10d').replace(f'(%r11,%{m[2]},4)', '(%r11,%r10,4)')
muts.append(text[:s] + body + text[e:])
for n, t in enumerate(muts):
    open(f'{out}/mut{n}.s', 'w').write(t)
# Wrong entry count (amd64_win) and a misplaced self-copy (text only).
open(f'{out}/mutn.s', 'w').write(sub('d_arg_0', 'cmpl $8, %r10d', 'cmpl $9, %r10d', win))
open(f'{out}/mutc.s', 'w').write(sub('d_add_0', '\tcmpl $8, %r10d\n', norm + '\tcmpl $8, %r10d\n'))

for n, name in enumerate(("d_arg_0", "d_opaque_0", "d_add_0", "d_loaduw_0", "d_add_1")):
    reject(str(n), f"{name} is ", [expect_path, "asm", f"{out}/mut{n}.s"])
reject("entries", "d_arg_0 compares against 9, want 8 entries", [expect_path, "asm", f"{out}/mutn.s"])
reject("self-copy", "d_add_0: text ", [expect_path, "both", f"{out}/mutc.s", jt_o])
reject("self-copy-asm", "d_add_0 is bad", [expect_path, "asm", f"{out}/mutc.s"])

# Instruction boundaries: an immediate ending like `movl %r10d, %r10d` is no
# self-copy (d_addmagic_0 above; its bytes must be there), and a self-copy after
# an immediate that looks like a REX prefix is one.
obj_bytes = open(jt_o, 'rb').read()
if obj_bytes.count(bytes.fromhex('004589d24183fa08')) != 1:
    raise SystemExit('FAIL: p118 d_addmagic_0: immediate bytes not found before the compare')
# ext_1: the zero-extension of the stored value precedes the selector's `addl`.
ext_s = text[text.index('\next_1:\n'):text.index('/* end function ext_1 */')]
if not re.search(r'\tmovl %eax, %eax\n\tmovq %rax, \(%\w+\)\n\taddl \$4294967293, %eax\n\tcmpl \$8, %eax\n', ext_s):
    raise SystemExit('FAIL: p118 ext_1: expected instructions not found:\n' + ext_s)
if len(re.findall(rb'\x89\xc0[\x48\x49]\x89.{1,3}\x83\xc0\xfd\x83\xf8\x08', obj_bytes, re.S)) != 1:
    raise SystemExit('FAIL: p118 ext_1: expected bytes not found')
PYEOF
python3 -S -E "$DIR/mk_selfcopy.py" "$FIX_DIR"
if [ "$HT" = amd64_sysv ]; then
  for x in selfcopy wide; do
    "$CC_BIN" -c "$FIX_DIR/$x.s" -o "$FIX_DIR/$x.as.o"
    undefined=$(nm -u "$FIX_DIR/$x.as.o") || fail "$x.s: nm -u failed"
    [ -z "$undefined" ] || fail "$x.s has undefined symbols"
  done
fi
grep -qx 'ext_1 live 8' "$F/jtbl_expect.txt" || fail "ext_1 expectation"
grep -qx 'd_addmagic_0 direct 8' "$F/jtbl_expect.txt" || fail "d_addmagic_0 expectation"
python3 -S -EB - "$DIR" "$FIX_DIR" <<'PYEOF'
import sys
directory, tmp = sys.argv[1:3]
sys.path.insert(0, directory)
import check_dispatch

def run_main(argv):
    old_argv = sys.argv
    check_dispatch.objdump_used = False
    sys.argv = ["check_dispatch.py", *argv]
    try:
        check_dispatch.main()
    finally:
        sys.argv = old_argv

def reject(label, want, argv):
    try:
        run_main(argv)
    except SystemExit as exc:
        msg = str(exc)
        if not msg.startswith("FAIL: p118 ") or want not in msg:
            raise SystemExit(f"FAIL: p118 mutation {label}: rejected for another reason: {msg}")
        return
    raise SystemExit(f"FAIL: p118 checker accepts mutation {label}")

run_main([f"{tmp}/selfcopy_expect.txt", "both", f"{tmp}/selfcopy.s", f"{tmp}/selfcopy_ok.o"])
reject("elf-self-copy-both", "selfcopy: text ", [f"{tmp}/selfcopy_expect.txt", "both", f"{tmp}/selfcopy.s", f"{tmp}/selfcopy_bad.o"])
reject("elf-self-copy-obj", "selfcopy is bad", [f"{tmp}/selfcopy_expect.txt", "obj", f"{tmp}/selfcopy_bad.o"])
reject("elf-self-copy-gap", "selfcopy is bad", [f"{tmp}/selfcopy_expect.txt", "obj", f"{tmp}/selfcopy_gap.o"])
reject("table-entry", "jump target 0x41 is no instruction", [f"{tmp}/selfcopy_expect.txt", "both", f"{tmp}/selfcopy.s", f"{tmp}/bad_entry.o"])
reject("jae", "jump target 0x41 is no instruction", [f"{tmp}/selfcopy_expect.txt", "both", f"{tmp}/selfcopy.s", f"{tmp}/bad_jae.o"])
reject("lea", "lea addresses 0x21, the table is at 0x20", [f"{tmp}/selfcopy_expect.txt", "both", f"{tmp}/selfcopy.s", f"{tmp}/bad_lea.o"])
run_main([f"{tmp}/wide_expect.txt", "both", f"{tmp}/wide.s", f"{tmp}/wide_ok.o"])
reject("imm8", "compares against 4294967168 entries", [f"{tmp}/wide_expect.txt", "both", f"{tmp}/wide.s", f"{tmp}/wide_bad.o"])
PYEOF
echo "p118 dispatch checker rejects 15 mutations"

rejects() { # $1 label, $2 text the report must contain, then the checker command
  label=$1
  want=$2
  shift 2
  if python3 -S -E "$@" > "$FIX_DIR/mut.out" 2>&1; then
    fail "checker accepts mutation $label"
  fi
  grep -q '^FAIL: p118 ' "$FIX_DIR/mut.out" && grep -qF "$want" "$FIX_DIR/mut.out" || {
    cat "$FIX_DIR/mut.out" >&2
    fail "mutation $label: rejected for another reason"
  }
}

# 1b. GVN folds exactly the constant comparisons.
_g_pids=""
for T in amd64_sysv amd64_win arm64 arm64_apple; do
  "$QBE" -t "$T" -d G -o /dev/null "$F/bounds.ssa" 2> "$FIX_DIR/g_$T.txt" &
  _g_pids="${_g_pids:+$_g_pids }$!"
done
_g_rc=0
for _gp in $_g_pids; do
  wait "$_gp" || _g_rc=$?
done
[ "$_g_rc" -eq 0 ] || fail "bounds.ssa -d G failed"
for T in amd64_sysv amd64_win arm64 arm64_apple; do
  python3 -S -E "$DIR/check_gvn.py" "$F/bounds_expect.txt" "$FIX_DIR/g_$T.txt"
done
# The checker must reject another relation and an unused result.
python3 -S -E - "$FIX_DIR/g_amd64_sysv.txt" "$FIX_DIR" <<'PYEOF'
import re, sys
text, out = open(sys.argv[1]).read(), sys.argv[2]
s = text.index('> After GVN:', text.index('**** Function r2_extsw_csgel_2 ****'))
e = text.index('\n> ', s)
for n, (pat, rep) in enumerate([(r'\bcsgel\b', 'csltl'), (r'\bretw %\S+', 'retw 0')]):
    body, k = re.subn(pat, rep, text[s:e])
    if k != 1:
        raise SystemExit(f'FAIL: p118 gvn mutation {n}: {k} matches')
    open(f'{out}/gmut{n}.txt', 'w').write(text[:s] + body + text[e:])
PYEOF
for n in 0 1; do
  rejects "gvn$n" "p118 gvn: r2_extsw_csgel_2: want keep" "$DIR/check_gvn.py" "$F/bounds_expect.txt" "$FIX_DIR/gmut$n.txt"
done
echo "p118 gvn checker rejects 2 mutations"

fi # CROSS (1a, 1b)
}

# Hoist C driver sanitizer probe so paired host/benchmark sections share the result.
DRV_SAN=""
if [ "$HOST_CHECKS" = 1 ]; then
  if printf 'int main(void){return 0;}\n' | "$CC_BIN" -x c - -fsanitize=undefined,alignment -fno-sanitize-recover=all \
    -o "$FIX_DIR/drv_probe" 2>/dev/null && "$FIX_DIR/drv_probe"; then
    DRV_SAN="-fsanitize=undefined,alignment -fno-sanitize-recover=all"
  elif [ "${PION_REQUIRE_SANITIZERS:-0}" = 1 ]; then
    fail "needs UBSan for the C driver (PION_REQUIRE_SANITIZERS=1) but $CC_BIN cannot build one"
  fi
  echo "p118 C driver sanitizers: ${DRV_SAN:-<none>}"
fi

# Start ASan+UBSan QBE build early when no prebuilt PION_QBE_SAN is provided.
SAN_QBE=""
_SAN_BUILD_PID=""
if [ "$CROSS" = 1 ]; then
  if [ -n "${PION_QBE_SAN:-}" ] && [ -x "$PION_QBE_SAN" ]; then
    SAN_QBE="$PION_QBE_SAN"
  else
    mkdir -p "$FIX_DIR/sanq"
    (
      _src=0
      CC="$CC_BIN" sh "$ROOT_DIR/scripts/build-qbe-san.sh" "$FIX_DIR/sanq" >"$FIX_DIR/san_build.log" 2>&1 || _src=$?
      echo "$_src" >"$FIX_DIR/san_build.rc"
      exit "$_src"
    ) &
    _SAN_BUILD_PID=$!
    _P118_PIDS="${_P118_PIDS:+$_P118_PIDS }$_SAN_BUILD_PID"
  fi
fi

# 1c + 2. Host execution against C oracles and p114 loop tables.
p118_host_and_cfg() {
  # (2048 + 5 * 12 * 4 * 2) inputs x 63 tables; 18 * 5 inputs x 432 comparisons.
  EXPECT_RUN="jtbl 159264
bounds 38880
total 198144 bad 0"
  host_run() { # $1 label, then objects / assembly files
    label=$1
    shift
    "$CC_BIN" -O1 $DRV_SAN "$TMP_DIR/check_host.o" "$@" -o "$TMP_DIR/check_$label"
    UBSAN_OPTIONS=halt_on_error=1:print_stacktrace=1 "$TMP_DIR/check_$label" > "$TMP_DIR/check_$label.out" || {
      cat "$TMP_DIR/check_$label.out" >&2
      fail "host $label: C driver reported failures"
    }
    printf '%s\n' "$EXPECT_RUN" > "$TMP_DIR/check.want"
    if ! cmp -s "$TMP_DIR/check.want" "$TMP_DIR/check_$label.out"; then
      diff -u "$TMP_DIR/check.want" "$TMP_DIR/check_$label.out" >&2 || true
      fail "host $label: unexpected driver output"
    fi
    echo "p118 host $label: 198144 checks, bad 0"
  }
  cfg_run() { # $1 label, $2 object or assembly file
    "$CC_BIN" -O1 $DRV_SAN "$TMP_DIR/check_cfg.o" "$2" -o "$TMP_DIR/cfg_check_$1"
    UBSAN_OPTIONS=halt_on_error=1:print_stacktrace=1 "$TMP_DIR/cfg_check_$1" > "$TMP_DIR/cfg_$1.out" || {
      tail -5 "$TMP_DIR/cfg_$1.out" >&2
      fail "p114 tables $1: C driver reported failures"
    }
    [ "$(wc -l < "$TMP_DIR/cfg_$1.out" | tr -d ' ')" -eq 14 ] || fail "p114 tables $1: output length"
    [ "$(tail -1 "$TMP_DIR/cfg_$1.out")" = "total 133172 bad 0" ] || fail "p114 tables $1: $(tail -1 "$TMP_DIR/cfg_$1.out")"
    echo "p118 p114 tables $1: total 133172 bad 0"
  }
  if [ -n "$HT" ]; then
    "$CC_BIN" -O1 $DRV_SAN -c "$F/check.c" -o "$TMP_DIR/check_host.o" &
    _P_CH=$!
    "$CC_BIN" -O1 $DRV_SAN -c "$CFG_DIR/check.c" -o "$TMP_DIR/check_cfg.o" &
    _P_CC=$!
    for x in jtbl bounds; do
      if [ "$x" = jtbl ] && [ "$HT" = amd64_sysv ] && [ -f "$PRE_DIR/jt.s" ]; then
        cp "$PRE_DIR/jt.s" "$PRE_DIR/h_jtbl.s"
      else
        "$QBE" -t "$HT" -o "$PRE_DIR/h_$x.s" "$F/$x.ssa"
      fi
    done
    "$QBE" -t "$HT" -o "$PRE_DIR/cfg_h.s" "$CFG_DIR/cfg.ssa"
    wait "$_P_CH"
    wait "$_P_CC"
    host_run text "$PRE_DIR/h_jtbl.s" "$PRE_DIR/h_bounds.s"
    cfg_run text "$PRE_DIR/cfg_h.s"
    if [ "$OBJ" = 1 ]; then
      for x in jtbl bounds; do
        if [ "$x" = jtbl ] && [ "$HT" = amd64_sysv ] && [ -f "$PRE_DIR/jt.o" ]; then
          cp "$PRE_DIR/jt.o" "$PRE_DIR/h_jtbl.o"
        else
          "$QBE" -t "$HT" --obj -o "$PRE_DIR/h_$x.o" "$F/$x.ssa"
        fi
      done
      host_run obj "$PRE_DIR/h_jtbl.o" "$PRE_DIR/h_bounds.o"
      "$QBE" -t "$HT" --obj -o "$PRE_DIR/cfg_h.o" "$CFG_DIR/cfg.ssa"
      cfg_run obj "$PRE_DIR/cfg_h.o"
      cmp "$TMP_DIR/cfg_text.out" "$TMP_DIR/cfg_obj.out" || fail "p114 tables: --obj and text disagree"
    else
      echo "NOTE: no direct object route on $HOST_S/$HOST_M; text assembly only"
    fi
  else
    echo "NOTE: no QBE target for $HOST_S/$HOST_M; skipping host execution"
  fi
  LOOPS="sink7 sink11 sink14 sink18 sink23 pred14 dup14 dup23"
  for x in $LOOPS; do
    echo "$x direct 9"
  done > "$TMP_DIR/loops.txt"
  if [ "$HT" = amd64_sysv ] && [ -f "$PRE_DIR/cfg_h.s" ]; then
    cp "$PRE_DIR/cfg_h.s" "$PRE_DIR/sysv.s"
  else
    "$QBE" -t amd64_sysv -o "$PRE_DIR/sysv.s" "$CFG_DIR/cfg.ssa"
  fi
  if [ "$HT" = amd64_sysv ] && [ "$OBJ" = 1 ] && [ -f "$PRE_DIR/cfg_h.o" ]; then
    cp "$PRE_DIR/cfg_h.o" "$PRE_DIR/sysv.o"
  else
    "$QBE" -t amd64_sysv --obj -o "$PRE_DIR/sysv.o" "$CFG_DIR/cfg.ssa"
  fi
  python3 -S -E "$DIR/check_dispatch.py" "$TMP_DIR/loops.txt" both "$PRE_DIR/sysv.s" "$PRE_DIR/sysv.o"
  "$QBE" -t amd64_sysv -d R -o /dev/null "$CFG_DIR/cfg.ssa" 2> "$TMP_DIR/r.txt"
  python3 -S -E - "$TMP_DIR/r.txt" $LOOPS <<'PYEOF'
import re, sys
parts = re.split(r'\*\*\*\* Function (\S+) \*\*\*\*', open(sys.argv[1]).read())
body = dict(zip(parts[1::2], parts[2::2]))
sunk = {n: int(re.search(r'sunk homes: (\d+)', body[n])[1]) for n in sys.argv[2:]}
both = [n for n, k in sunk.items() if k > 0]
if len(both) < 4:
    raise SystemExit(f'FAIL: p118 sunk homes {sunk}')
print(f'p118 p114 tables: %r10 selector and sunk homes together in {len(both)} functions ({sum(sunk.values())} homes)')
PYEOF
}

# 3. Real programs against C.
p118_bench_one() {
  NAME="$1"
  _bdir="$TMP_DIR/bench_$NAME"
  mkdir -p "$_bdir/cas"
  case "$NAME" in
    bytecode_vm) SRC="$ROOT_DIR/benchmarks/v2/pion/$NAME.pion"; CSRC="$ROOT_DIR/benchmarks/v2/c/$NAME.c" ;;
    *) SRC="$ROOT_DIR/benchmarks/pion/$NAME.pion"; CSRC="$ROOT_DIR/benchmarks/c/$NAME.c" ;;
  esac
  if [ "$HOST_CHECKS" = 0 ]; then
    PION_CACHE_DIR="$_bdir/cas" "$PIONC" build --emit-ssa "$F/${NAME}_dev.ssa" -o "$_bdir/${NAME}_dev" "$SRC"
    PION_CACHE_DIR="$_bdir/cas" "$PIONC" build --release --emit-ssa "$F/${NAME}_release.ssa" -o "$_bdir/${NAME}_release" "$SRC"
    return 0
  fi
  "$CC_BIN" -O2 -o "$_bdir/c_$NAME" "$CSRC" -lm &
  _p_cc=$!
  PION_CACHE_DIR="$_bdir/cas" "$PIONC" build --emit-ssa "$F/${NAME}_dev.ssa" -o "$_bdir/${NAME}_dev" "$SRC"
  PION_CACHE_DIR="$_bdir/cas" "$PIONC" build --release --emit-ssa "$F/${NAME}_release.ssa" -o "$_bdir/${NAME}_release" "$SRC"
  wait "$_p_cc"
  "$_bdir/c_$NAME" > "$_bdir/c_$NAME.out"
  [ -s "$_bdir/c_$NAME.out" ] || fail "C $NAME printed nothing"
  for MODE in dev release; do
    "$_bdir/${NAME}_$MODE" > "$_bdir/${NAME}_$MODE.out"
    cmp "$_bdir/c_$NAME.out" "$_bdir/${NAME}_$MODE.out" || fail "$NAME $MODE output differs from C"
    echo "p118 $NAME $MODE: output == C"
  done
  if [ "$NAME" = bytecode_vm ]; then
    for MODE in dev release; do
      IN="$F/bytecode_vm_$MODE.ssa"
      VM=$(sed -n 's/^.*function .*\$\([A-Za-z0-9_.]*run_vm[A-Za-z0-9_.]*\)(.*/\1/p' "$IN")
      [ "$(printf '%s\n' "$VM" | wc -l | tr -d ' ')" -eq 1 ] && [ -n "$VM" ] || fail "bytecode_vm $MODE: run_vm is '$VM'"
      NT=$(awk -v f="\$$VM(" '/^(export |weak )?function /{on = index($0, f) > 0} on && $1 == "jtbl" {print NF - 3}' "$IN")
      echo "$VM direct $NT" > "$_bdir/vm_expect_$MODE.txt"
      "$QBE" -t amd64_sysv -o "$_bdir/vm_$MODE.s" "$IN"
      "$QBE" -t amd64_sysv --obj -o "$_bdir/vm_$MODE.o" "$IN"
      python3 -S -E "$DIR/check_dispatch.py" "$_bdir/vm_expect_$MODE.txt" both "$_bdir/vm_$MODE.s" "$_bdir/vm_$MODE.o"
    done
  else
    for MODE in dev release; do
      IN="$F/fannkuchredux_$MODE.ssa"
      "$QBE" -d G -o /dev/null "$IN" 2> "$_bdir/fann_$MODE.g"
      grep -q '> After GVN:' "$_bdir/fann_$MODE.g" || fail "fannkuchredux $MODE: no GVN dump"
      A=$(grep -c 'cslel .*, 2147483648$' "$_bdir/fann_$MODE.g" || true)
      [ "$A" -eq 0 ] || fail "fannkuchredux $MODE: $A widened bounds left after GVN"
      echo "p118 fannkuchredux $MODE: 0 widened bounds after GVN"
    done
  fi
}

p118_run_all() {
  _lane1_dir="$FIX_DIR/l1"
  _lane2_dir="$FIX_DIR/l2"
  mkdir -p "$_lane1_dir/cas" "$_lane2_dir/cas"
  if [ "$HOST_CHECKS" = 1 ]; then
    (
      set -eu
      TMP_DIR="$_lane1_dir"
      export PION_CACHE_DIR="$_lane1_dir/cas"
      p118_cross_1ab
      p118_host_and_cfg
    ) >"$FIX_DIR/lane1.log" 2>&1 &
    _l1_pid=$!
    _P118_PIDS="${_P118_PIDS:+$_P118_PIDS }$_l1_pid"
    (
      set -eu
      TMP_DIR="$_lane2_dir"
      export PION_CACHE_DIR="$_lane2_dir/cas"
      p118_bench_one bytecode_vm
    ) >"$FIX_DIR/lane2.log" 2>&1 &
    _l2_pid=$!
    _P118_PIDS="${_P118_PIDS:+$_P118_PIDS }$_l2_pid"
    _l3_dir="$FIX_DIR/l3"
    mkdir -p "$_l3_dir/cas"
    (
      set -eu
      TMP_DIR="$_l3_dir"
      export PION_CACHE_DIR="$_l3_dir/cas"
      p118_bench_one fannkuchredux
    ) >"$FIX_DIR/lane3.log" 2>&1 &
    _l3_pid=$!
    _P118_PIDS="${_P118_PIDS:+$_P118_PIDS }$_l3_pid"
    _rc1=0; _rc2=0; _rc3=0
    wait "$_l1_pid" || _rc1=$?
    wait "$_l2_pid" || _rc2=$?
    wait "$_l3_pid" || _rc3=$?
    _P118_PIDS="$_SAN_BUILD_PID"
    cat "$FIX_DIR/lane1.log" "$FIX_DIR/lane2.log" "$FIX_DIR/lane3.log"
    [ "$_rc1" -eq 0 ] && [ "$_rc2" -eq 0 ] && [ "$_rc3" -eq 0 ] || fail "parallel lanes failed (l1=$_rc1 l2=$_rc2 l3=$_rc3)"
  else
    (
      set -eu
      TMP_DIR="$_lane1_dir"
      export PION_CACHE_DIR="$_lane1_dir/cas"
      p118_cross_1ab
    ) >"$FIX_DIR/lane1.log" 2>&1 &
    _l1_pid=$!
    _P118_PIDS="${_P118_PIDS:+$_P118_PIDS }$_l1_pid"
    (
      set -eu
      TMP_DIR="$_lane2_dir"
      export PION_CACHE_DIR="$_lane2_dir/cas"
      p118_bench_one bytecode_vm
      p118_bench_one fannkuchredux
    ) >"$FIX_DIR/lane2.log" 2>&1 &
    _l2_pid=$!
    _P118_PIDS="${_P118_PIDS:+$_P118_PIDS }$_l2_pid"
    _rc1=0; _rc2=0
    wait "$_l1_pid" || _rc1=$?
    wait "$_l2_pid" || _rc2=$?
    _P118_PIDS="$_SAN_BUILD_PID"
    cat "$FIX_DIR/lane1.log" "$FIX_DIR/lane2.log"
    [ "$_rc1" -eq 0 ] && [ "$_rc2" -eq 0 ] || fail "parallel offload lanes failed (l1=$_rc1 l2=$_rc2)"
  fi
}

p118_run_all

if [ "$CROSS" = 1 ]; then
# 4. ASan + UBSan QBE (bounded parallel replay).
if [ -n "$_SAN_BUILD_PID" ]; then
  _san_wait_rc=0
  wait "$_SAN_BUILD_PID" || _san_wait_rc=$?
  _SAN_BUILD_PID=""
  _P118_PIDS=""
  SAN_RC="$(cat "$FIX_DIR/san_build.rc" 2>/dev/null || echo "$_san_wait_rc")"
  if [ "$SAN_RC" -eq 0 ]; then
    SAN_QBE="$FIX_DIR/sanq/qbe"
  elif [ "$SAN_RC" -ne 77 ]; then
    [ -f "$FIX_DIR/san_build.log" ] && cat "$FIX_DIR/san_build.log" >&2
    fail "ASan+UBSan QBE build failed (exit $SAN_RC)"
  fi
fi
if [ -n "$SAN_QBE" ]; then
  export ASAN_OPTIONS="detect_leaks=0:halt_on_error=1:detect_stack_use_after_return=0:fast_unwind_on_malloc=0:quarantine_size_mb=16"
  export UBSAN_OPTIONS="halt_on_error=1:print_stacktrace=1"
  python3 -S -E - "$QBE" "$SAN_QBE" "$FIX_DIR" "$PRE_DIR" "$HT" "$OBJ" \
    "$F/jtbl.ssa" "$F/bounds.ssa" "$CFG_DIR/cfg.ssa" "$F/bytecode_vm_dev.ssa" \
    "$F/bytecode_vm_release.ssa" "$F/fannkuchredux_dev.ssa" "$F/fannkuchredux_release.ssa" <<'PYEOF'
import os, subprocess, sys
from concurrent.futures import ThreadPoolExecutor

qbe, san_qbe, tmp_dir, pre_dir, ht, obj_s = sys.argv[1:7]
inputs = sys.argv[7:]
targets = ["amd64_sysv", "arm64_apple", "arm64", "amd64_win"]
# Reuse already-emitted out/qbe references from sections 1-3 where available.
jtbl_ssa, bounds_ssa, cfg_ssa = inputs[0], inputs[1], inputs[2]
pre_refs = {
    (jtbl_ssa, "amd64_sysv", False): os.path.join(pre_dir, "jt.s"),
    (jtbl_ssa, "amd64_sysv", True): os.path.join(pre_dir, "jt.o"),
    (jtbl_ssa, "amd64_win", False): os.path.join(pre_dir, "jt_win.s"),
    (cfg_ssa, "amd64_sysv", False): os.path.join(pre_dir, "sysv.s"),
    (cfg_ssa, "amd64_sysv", True): os.path.join(pre_dir, "sysv.o"),
}
if ht:
    pre_refs[(jtbl_ssa, ht, False)] = os.path.join(pre_dir, "h_jtbl.s")
    pre_refs[(bounds_ssa, ht, False)] = os.path.join(pre_dir, "h_bounds.s")
    pre_refs[(cfg_ssa, ht, False)] = os.path.join(pre_dir, "cfg_h.s")
    if obj_s == "1":
        pre_refs[(jtbl_ssa, ht, True)] = os.path.join(pre_dir, "h_jtbl.o")
        pre_refs[(bounds_ssa, ht, True)] = os.path.join(pre_dir, "h_bounds.o")
        pre_refs[(cfg_ssa, ht, True)] = os.path.join(pre_dir, "cfg_h.o")

tasks = []
idx = 0
for inp in inputs:
    for t in targets:
        tasks.append((idx, inp, ["-t", t], pre_refs.get((inp, t, False))))
        idx += 1
        if t in ("amd64_sysv", "arm64_apple"):
            tasks.append((idx, inp, ["-t", t, "--obj"], pre_refs.get((inp, t, True))))
            idx += 1
assert len(tasks) == 42, f"expected 42 replay tasks, got {len(tasks)}"
jobs = min(os.cpu_count() or 1, 4)

def run_one(item):
    i, inp, opts, reuse = item
    ref_out = reuse if (reuse and os.path.isfile(reuse)) else os.path.join(tmp_dir, f"ref_{i}.out")
    san_out = os.path.join(tmp_dir, f"san_{i}.out")
    if ref_out != reuse:
        r1 = subprocess.run([qbe, *opts, "-o", ref_out, inp])
        if r1.returncode != 0:
            raise SystemExit(f"FAIL: p118 out/qbe {' '.join(opts)} {inp}")
    r2 = subprocess.run([san_qbe, *opts, "-o", san_out, inp], capture_output=True, text=True)
    if r2.returncode != 0:
        sys.stderr.write(r2.stderr)
        raise SystemExit(f"FAIL: p118 sanitized QBE {' '.join(opts)} {inp}")
    if r2.stderr:
        sys.stderr.write(r2.stderr)
        raise SystemExit(f"FAIL: p118 sanitized QBE {' '.join(opts)} {inp} wrote diagnostics")
    with open(ref_out, "rb") as f1, open(san_out, "rb") as f2:
        if f1.read() != f2.read():
            raise SystemExit(f"FAIL: p118 sanitized QBE {' '.join(opts)} {inp}: output differs from out/qbe")

with ThreadPoolExecutor(max_workers=jobs) as pool:
    list(pool.map(run_one, tasks))
PYEOF
  echo "p118 ASan+UBSan QBE: 42 outputs (7 inputs, 4 targets text, 2 --obj) clean and equal to out/qbe"
elif [ "${PION_REQUIRE_SANITIZERS:-0}" = 1 ]; then
  fail "needs ASan+UBSan (PION_REQUIRE_SANITIZERS=1) but $CC_BIN cannot build one"
else
  echo "NOTE: $CC_BIN -fsanitize=address,undefined unavailable; skipping the sanitized QBE replay"
fi

fi # CROSS (4)

echo "PASS: p118_qbe_jtbl_idx_and_widecmp"
