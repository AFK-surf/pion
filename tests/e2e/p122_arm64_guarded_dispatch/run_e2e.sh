#!/bin/sh
# P122: guarded jump-table dispatch copies with shared jump tables (Opt-Track U;
# Lean: tests/lean/proofs/QbeArm64GuardedDispatch.lean).
#   main.c replicatedispatch, after rega / simpljmp for amd64* and arm64*:
#   a hot loop-internal predecessor (b->loop >= head->loop, not only a strict
#   back edge) ending in `jmp` to a short guard block (>= 3 predecessors, no
#   call, <= 16 instructions) of which either side is a private short jump
#   table (one predecessor, <= 32 entries, no call, <= 16 instructions) gets
#   the guard appended and its own copy of the table block sharing the single
#   jump table via jtbl_owner (<= 24 copies per function).
# Verifies:
#   1. gen_il.py dispatch.ssa: `guarded` / `guarded_rev` (table on either side
#      of the guard, default, duplicate entries, per-iteration stores) go from
#      1 to 5 `br` sites on arm64_apple, text and Mach-O `--obj` alike;
#      `dual_bigfirst` / `dual_bigsecond` (both guard sides are tables, the
#      33-entry one on either side) both copy the 5-entry table (2 -> 6
#      sites); `reshare` (a rewritten predecessor shares the other table with
#      the guard, and edges into it then see that table) copies no shared
#      table (6 sites); `cap31` (31 arms back to the guard) stops at the
#      24-copy limit (1 + 24 sites); the eight `c_*` controls (call in the guard / table, > 16 instructions in
#      the guard / table, 33 entries, a shared table, two guard predecessors,
#      no loop) keep theirs; amd64* and arm64* replicate dispatch sites while
#      sharing one jump table per original table, and rv64 keeps one indirect
#      branch per table (check_sites.py, which must reject a dropped `br`, a
#      duplicate jump table, a text/--obj mismatch and a missing function).
#   2. Eight QBE mutants (mk_mutants.py): six each without one condition, so
#      exactly the control aimed at it gets copies (every control is a near
#      miss), and MaxSites 23 / 25, which move cap31 to 24 / 26 sites.
#   3. check.c: 14 functions x 512 rounds x 34 bounds (n = -1..32; selectors
#      0..4, 0x80000000, 0xffffffff, arbitrary words; wrapping arithmetic),
#      result and all 32 trace slots against a C reference: natively through
#      arm64_apple text and --obj on macOS ARM64 (amd64_sysv text and --obj on
#      Linux x86-64), the driver under UBSan.
#   4. bytecode_vm (benchmarks/v2) dev / --release prints the C program's
#      output (through the copied dispatch on amd64* / arm64*); the --release
#      run_vm has 24 replicated indirect branches sharing 1 jump table on
#      amd64* / arm64* (text == --obj on arm64_apple) and one indirect branch
#      on rv64.
#   5. An ASan + UBSan QBE (first report fatal) replays dispatch.ssa and both
#      bytecode_vm SSA files for six targets (text, plus --obj for arm64_apple
#      and amd64_sysv) with output equal to out/qbe byte for byte; the
#      mutants of 2 are built from the same sanitized objects.
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
DIR="$ROOT_DIR/tests/e2e/p122_arm64_guarded_dispatch"
QBE="${PION_QBE:-$ROOT_DIR/out/qbe}"
CC_BIN="${CC:-cc}"
TMP_DIR=$(mktemp -d)
P122_BG_PIDS=""
cleanup_p122() {
  for _p in $P122_BG_PIDS; do
    [ -n "$_p" ] || continue
    kill "$_p" >/dev/null 2>&1 || true
    wait "$_p" >/dev/null 2>&1 || true
  done
  rm -rf "$TMP_DIR"
}
trap cleanup_p122 EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"
mkdir -p "$PION_CACHE_DIR"
fail() {
  echo "FAIL: p122 $*" >&2
  exit 1
}
[ -x "$QBE" ] || fail "QBE binary not found at $QBE"

F="$TMP_DIR/fix"
TARGETS="arm64_apple arm64 amd64_sysv amd64_win amd64_apple rv64"

# 1. Dispatch sites per target; arm64_apple text == --obj (bounded parallel qbe).
check_targets() { # input SSA, output prefix, expectations
  python3 -SEB - "$QBE" "$DIR" "$1" "$2" "$3" $TARGETS <<'PYEOF'
from concurrent.futures import ThreadPoolExecutor
import os, subprocess, sys
qbe, directory, inp, prefix, expect = sys.argv[1:6]
targets = sys.argv[6:]
tasks = [(["-t", t, "-o", f"{prefix}_{t}.s", inp], t) for t in targets]
tasks.append((["-t", "arm64_apple", "--obj", "-o", f"{prefix}.o", inp], "arm64_apple_obj"))
def run_qbe(item):
    opts, label = item
    r = subprocess.run([qbe, *opts])
    if r.returncode != 0:
        raise SystemExit(f"FAIL: p122 qbe {label} exited {r.returncode}")
jobs = min(os.cpu_count() or 1, 3)
with ThreadPoolExecutor(max_workers=jobs) as pool:
    list(pool.map(run_qbe, tasks))
sys.path.insert(0, directory)
from check_sites import check
for target in targets:
    print(check(expect, target, f"{prefix}_{target}.s"))
print(check(expect, "arm64_apple", prefix + "_arm64_apple.s", prefix + ".o"))
PYEOF
}

# Start section 4 (bytecode_vm dev/release + check_targets) early: independent of 1-3.
mkdir -p "$F" "$TMP_DIR/cas_vm"
SRC="$ROOT_DIR/benchmarks/v2/pion/bytecode_vm.pion"
HOST="$(uname -s)/$(uname -m)"
(
  "$CC_BIN" -O2 -o "$TMP_DIR/c_vm" "$ROOT_DIR/benchmarks/v2/c/bytecode_vm.c" -lm
  "$TMP_DIR/c_vm" > "$TMP_DIR/c_vm.out"
  [ -s "$TMP_DIR/c_vm.out" ] || fail "C bytecode_vm printed nothing"
  for MODE in dev release; do
    FLAG=""
    [ "$MODE" = release ] && FLAG="--release"
    PION_CACHE_DIR="$TMP_DIR/cas_vm" "$PIONC" build $FLAG --emit-ssa "$F/vm_$MODE.ssa" -o "$TMP_DIR/vm_$MODE" "$SRC"
    "$TMP_DIR/vm_$MODE" > "$TMP_DIR/vm_$MODE.out"
    cmp "$TMP_DIR/c_vm.out" "$TMP_DIR/vm_$MODE.out" || fail "bytecode_vm $MODE output differs from C"
    echo "p122 bytecode_vm $MODE ($HOST): output == C"
  done
  IN="$F/vm_release.ssa"
  VM=$(sed -n 's/^.*function .*\$\([A-Za-z0-9_.]*run_vm[A-Za-z0-9_.]*\)(.*/\1/p' "$IN")
  [ "$(printf '%s\n' "$VM" | wc -l | tr -d ' ')" -eq 1 ] && [ -n "$VM" ] || fail "bytecode_vm: run_vm is '$VM'"
  NT=$(awk -v f="\$$VM(" '/^(export |weak )?function /{on = index($0, f) > 0} on && $1 == "jtbl" {n++} END {print n + 0}' "$IN")
  [ "$NT" -eq 1 ] || fail "bytecode_vm: $VM has $NT jump tables, want 1"
  echo "$VM 1 24" > "$TMP_DIR/vm_expect.txt"
  check_targets "$IN" "$TMP_DIR/vm" "$TMP_DIR/vm_expect.txt"
) > "$TMP_DIR/sec4.log" 2>&1 &
VM_PID=$!
P122_BG_PIDS="$VM_PID"

# When PION_QBE_SAN_DIR is prebuilt, compile/link qbe_mutants beside section 1.
SAN=""
Q_CC="$CC_BIN"
Q="$TMP_DIR/sanq"
mkdir -p "$Q"
export ASAN_OPTIONS="detect_leaks=0:halt_on_error=1:detect_stack_use_after_return=0:fast_unwind_on_malloc=0:quarantine_size_mb=16"
export UBSAN_OPTIONS="halt_on_error=1:print_stacktrace=1"
MUT_BUILD_PID=""
MUTS=""
qbe_with() { # $1 main.c source, $2 output binary
  "$Q_CC" -std=c99 -O0 -g -w $SAN -fno-omit-frame-pointer -I "$Q_INC_DIR" -I "$ROOT_DIR/vendor/qbe" -c "$1" -o "$2.o"
  binary=$2
  set --
  for o in "$Q_OBJ_DIR"/*.o; do
    case "$o" in
      */main.c.o) continue ;;
    esac
    set -- "$@" "$o"
  done
  "$Q_CC" $SAN "$@" "$binary.o" -o "$binary"
}
if [ -n "${PION_QBE_SAN_DIR:-}" ] && [ -x "$PION_QBE_SAN_DIR/qbe" ] && [ -d "$PION_QBE_SAN_DIR/obj" ]; then
  SAN="-fsanitize=address,undefined -fno-sanitize-recover=all"
  Q_OBJ_DIR="$PION_QBE_SAN_DIR/obj"
  Q_INC_DIR="$PION_QBE_SAN_DIR"
  Q_BIN="$PION_QBE_SAN_DIR/qbe"
  [ -f "$PION_QBE_SAN_DIR/qbe.cc" ] && Q_CC="$(cat "$PION_QBE_SAN_DIR/qbe.cc")"
  (
    python3 -SE "$DIR/mk_mutants.py" "$ROOT_DIR/vendor/qbe/main.c" "$Q" > "$TMP_DIR/muts.txt"
    qbe_with "$Q/main_mutants.c" "$Q/qbe_mutants"
  ) > "$TMP_DIR/mut_build.log" 2>&1 &
  MUT_BUILD_PID=$!
  P122_BG_PIDS="$P122_BG_PIDS $MUT_BUILD_PID"
fi

python3 -SE "$DIR/gen_il.py" "$F"
[ "$(wc -l < "$F/expect.txt" | tr -d ' ')" -eq 14 ] || fail "expect.txt length"
check_targets "$F/dispatch.ssa" "$TMP_DIR/d" "$F/expect.txt"
"$QBE" -t amd64_sysv --obj -o "$TMP_DIR/d_sysv.o" "$F/dispatch.ssa"
# The checker must reject tampered output.
python3 -SE - "$TMP_DIR/d_arm64_apple.s" "$TMP_DIR/d.o" "$TMP_DIR/d_rv64.s" "$TMP_DIR" <<'PYEOF'
import re, sys
text, obj, rv64_text, out = open(sys.argv[1]).read(), open(sys.argv[2], 'rb').read(), open(sys.argv[3]).read(), sys.argv[4]
s = text.index('\n_guarded:\n')
e = text.index('/* end function guarded */', s)
body = text[s:e]
k = body.index('\tbr\tx')
# a: one copy's `br` gone; b: the function renamed away.
open(f'{out}/mut_a.s', 'w').write(text[:s] + body[:k] + '\tnop' + body[body.index('\n', k):] + text[e:])
open(f'{out}/mut_b.s', 'w').write(text.replace('_guarded_rev:', '_renamed:').replace('end function guarded_rev ', 'end function renamed '))
# c: one `br x17` word of the object turned into `nop`.
w = bytes.fromhex('20021fd6')  # br x17
if obj.count(w) != 62:
    raise SystemExit(f'FAIL: p122 object has {obj.count(w)} `br x17` words, want 62')
open(f'{out}/mut_c.o', 'wb').write(obj.replace(w, bytes.fromhex('1f2003d5'), 1))
# d: non-replicated target (rv64) with extra `jr` sites in guarded.
rs = rv64_text.index('\nguarded:\n')
re_end = rv64_text.index('/* end function guarded */', rs)
rbody = rv64_text[rs:re_end]
rk = rbody.index('\tjr ')
rline = rbody[rk:rbody.index('\n', rk) + 1]
open(f'{out}/mut_d.s', 'w').write(rv64_text[:rs] + rbody[:rk] + rline * 5 + rbody[rk + len(rline):] + rv64_text[re_end:])
# e: duplicate Ljt label definition in guarded on arm64_apple.
jt_m = re.search(r'^Ljt\d+:\n', body, re.M)
if not jt_m:
    raise SystemExit('FAIL: p122 no Ljt label in guarded')
open(f'{out}/mut_e.s', 'w').write(text[:s] + body[:jt_m.start()] + jt_m.group(0) + 'Ljt999999:\n' + body[jt_m.end():] + text[e:])
PYEOF
python3 -SEB - "$DIR" "$F/expect.txt" "$TMP_DIR" <<'PYEOF'
import sys
directory, expect_path, tmp = sys.argv[1:4]
sys.path.insert(0, directory)
from check_sites import check

cases = [
    ("dropped-br", "guarded has 4 indirect branches, want 5", (expect_path, "arm64_apple", f"{tmp}/mut_a.s")),
    ("missing", "function guarded_rev not found", (expect_path, "arm64_apple", f"{tmp}/mut_b.s")),
    ("obj-br", "guarded has 4 br words, text has 5", (expect_path, "arm64_apple", f"{tmp}/d_arm64_apple.s", f"{tmp}/mut_c.o")),
    ("other-target", "guarded has 5 indirect branches, want 1", (expect_path, "rv64", f"{tmp}/mut_d.s")),
    ("dup-jtbl", "guarded has 2 jump tables, want 1", (expect_path, "arm64_apple", f"{tmp}/mut_e.s")),
]
for label, want, args in cases:
    try:
        check(*args)
    except SystemExit as exc:
        msg = str(exc)
        if not msg.startswith("FAIL: p122 ") or want not in msg:
            raise SystemExit(f"FAIL: p122 mutation {label}: rejected for another reason: {msg}")
        continue
    raise SystemExit(f"FAIL: p122 checker accepts mutation {label}")
PYEOF
echo "p122 site checker rejects 5 mutations"

# Sanitized QBE objects (2 and 5); reuse prebuilt $PION_QBE_SAN_DIR when available.
if [ -n "$MUT_BUILD_PID" ]; then
  _mb_rc=0
  wait "$MUT_BUILD_PID" || _mb_rc=$?
  MUT_BUILD_PID=""
  P122_BG_PIDS="$VM_PID"
  [ "$_mb_rc" -eq 0 ] || { cat "$TMP_DIR/mut_build.log" >&2; fail "qbe_mutants build failed (exit $_mb_rc)"; }
  MUTS="$(cat "$TMP_DIR/muts.txt")"
else
  SAN_RC=0
  CC="$CC_BIN" sh "$ROOT_DIR/scripts/build-qbe-san.sh" "$Q" || SAN_RC=$?
  if [ "$SAN_RC" -eq 0 ]; then
    SAN="-fsanitize=address,undefined -fno-sanitize-recover=all"
    Q_OBJ_DIR="$Q/obj"
    Q_INC_DIR="$Q"
    Q_BIN="$Q/qbe"
    [ -f "$Q/qbe.cc" ] && Q_CC="$(cat "$Q/qbe.cc")"
  elif [ "$SAN_RC" -eq 77 ]; then
    if [ "${PION_REQUIRE_SANITIZERS:-0}" = 1 ]; then
      fail "needs ASan+UBSan (PION_REQUIRE_SANITIZERS=1) but $CC_BIN cannot build one"
    fi
    echo "NOTE: $CC_BIN -fsanitize=address,undefined unavailable; mutants unsanitized, no sanitized replay"
    mkdir -p "$Q/obj"
    printf '#define Deftgt T_amd64_sysv\n' > "$Q/config.h"
    python3 -SE - "$CC_BIN" "$ROOT_DIR/vendor/qbe" "$Q" <<'PYEOF'
import glob, os, subprocess, sys
from concurrent.futures import ThreadPoolExecutor
cc, qbe_dir, out_dir = sys.argv[1:4]
obj_dir = os.path.join(out_dir, "obj")
srcs = sorted(glob.glob("*.c", root_dir=qbe_dir) + glob.glob("amd64/*.c", root_dir=qbe_dir)
              + glob.glob("arm64/*.c", root_dir=qbe_dir) + glob.glob("rv64/*.c", root_dir=qbe_dir))
srcs = [s for s in srcs if s != "main.c"]
jobs = min(os.cpu_count() or 1, 8)
def build(s):
    o = os.path.join(obj_dir, s.replace("/", "_") + ".o")
    r = subprocess.run([cc, "-std=c99", "-O0", "-g", "-w", "-fno-omit-frame-pointer",
                        "-I", out_dir, "-I", qbe_dir, "-c", os.path.join(qbe_dir, s), "-o", o])
    if r.returncode != 0:
        raise SystemExit(1)
with ThreadPoolExecutor(max_workers=jobs) as pool:
    list(pool.map(build, srcs))
PYEOF
    Q_OBJ_DIR="$Q/obj"
    Q_INC_DIR="$Q"
    Q_BIN="$Q/qbe"
  else
    fail "sanitized QBE build failed (exit $SAN_RC)"
  fi
  if [ ! -x "$Q_BIN" ]; then
    qbe_with "$ROOT_DIR/vendor/qbe/main.c" "$Q_BIN"
  fi
  MUTS=$(python3 -SE "$DIR/mk_mutants.py" "$ROOT_DIR/vendor/qbe/main.c" "$Q")
  qbe_with "$Q/main_mutants.c" "$Q/qbe_mutants"
fi
[ "$(ls "$Q_OBJ_DIR"/*.o | wc -l | tr -d ' ')" -ge 20 ] || fail "sanitized QBE: objects missing"

# 2. Run each mutation in its own process (already compiled once above).
python3 -SEB - "$DIR" "$Q/qbe_mutants" "$TMP_DIR" "$F" $MUTS <<'PYEOF'
import os, subprocess, sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

directory, exe, tmp, fixtures = sys.argv[1:5]
sys.path.insert(0, directory)
from check_sites import check

muts = sys.argv[5:]
if len(muts) != 8 or len(set(muts)) != 8:
    raise SystemExit(f"FAIL: p122 expected 8 distinct mutants, got {muts}")
jobs = min(os.cpu_count() or 1, 4)
f = Path(fixtures)

def run_mutant(m):
    env = os.environ.copy()
    env.pop("P122_MUT", None)
    if m:
        env["P122_MUT"] = m
    out_s = Path(tmp) / f"m_{m}.s"
    r = subprocess.run([exe, "-t", "arm64_apple", "-o", out_s, f / "dispatch.ssa"],
                       env=env, capture_output=True, text=True)
    if r.returncode or r.stderr:
        sys.stderr.write(r.stderr)
        raise SystemExit(f"FAIL: p122 mutant {m} exited {r.returncode} or wrote diagnostics")
    if not m:
        if out_s.read_bytes() != (Path(tmp) / "d_arm64_apple.s").read_bytes():
            raise SystemExit("FAIL: p122 unmodified mutant output differs from QBE")
        return
    check(f / f"expect_{m}.txt", "arm64_apple", out_s)
    try:
        check(f / "expect.txt", "arm64_apple", out_s)
    except SystemExit as exc:
        if not str(exc).startswith("FAIL: p122 "):
            raise
    else:
        raise SystemExit(f"FAIL: p122 mutant {m} changes no control")

run_mutant(None)
with ThreadPoolExecutor(max_workers=jobs) as pool:
    list(pool.map(run_mutant, muts))
PYEOF
echo "p122 mutants: each of $MUTS changes exactly its control"

# 3. Host execution against the C reference.
DRV_SAN=""
if printf 'int main(void){return 0;}\n' | "$CC_BIN" -x c - -fsanitize=undefined -fno-sanitize-recover=all \
  -o "$TMP_DIR/drv_probe" 2>/dev/null && "$TMP_DIR/drv_probe"; then
  DRV_SAN="-fsanitize=undefined -fno-sanitize-recover=all"
elif [ "${PION_REQUIRE_SANITIZERS:-0}" = 1 ]; then
  fail "needs UBSan for the C driver (PION_REQUIRE_SANITIZERS=1) but $CC_BIN cannot build one"
fi
HOST="$(uname -s)/$(uname -m)"
case "$HOST" in
  Darwin/arm64|Darwin/aarch64) HT=arm64_apple ;;
  Linux/x86_64|Linux/amd64) HT=amd64_sysv ;;
  *) HT="" ;;
esac
host_run() { # $1 label, $2 object or assembly file
  # shellcheck disable=SC2086
  "$CC_BIN" -O1 $DRV_SAN "$TMP_DIR/check.o" "$2" -o "$TMP_DIR/check_$1"
  "$TMP_DIR/check_$1" > "$TMP_DIR/check_$1.out" || {
    cat "$TMP_DIR/check_$1.out" >&2
    fail "host $1: C driver reported failures"
  }
  [ "$(cat "$TMP_DIR/check_$1.out")" = "checks 243712 bad 0 opaque called" ] || fail "host $1: $(cat "$TMP_DIR/check_$1.out")"
  echo "p122 host $HT $1: 243712 checks (14 functions x 512 x 34), bad 0"
}
if [ -n "$HT" ]; then
  # shellcheck disable=SC2086
  "$CC_BIN" -O1 $DRV_SAN -c "$DIR/check.c" -o "$TMP_DIR/check.o"
  host_run text "$TMP_DIR/d_$HT.s"
  if [ "$HT" = arm64_apple ]; then
    host_run obj "$TMP_DIR/d.o"
  else
    host_run obj "$TMP_DIR/d_sysv.o"
  fi
else
  echo "NOTE: no direct-object QBE target for $HOST; skipping host execution"
fi

# 4. Join bytecode_vm check started alongside sections 1-3.
_vm_rc=0
wait "$VM_PID" || _vm_rc=$?
VM_PID=""
P122_BG_PIDS=""
cat "$TMP_DIR/sec4.log"
[ "$_vm_rc" -eq 0 ] || fail "bytecode_vm section failed (exit $_vm_rc)"

# 5. ASan + UBSan QBE replay (bounded parallel).
if [ -n "$SAN" ]; then
  python3 -SE - "$QBE" "$Q_BIN" "$TMP_DIR" "$F/dispatch.ssa" "$F/vm_dev.ssa" "$F/vm_release.ssa" <<'PYEOF'
import os, subprocess, sys
from concurrent.futures import ThreadPoolExecutor

qbe, san_qbe, tmp_dir = sys.argv[1:4]
inputs = sys.argv[4:]
targets = ["arm64_apple", "arm64", "amd64_sysv", "amd64_win", "amd64_apple", "rv64"]
# Sections 1 and 4 already emitted 8 dispatch and 7 release VM references.
dispatch, dev, release = inputs
tasks = []
for inp, prefix in ((dispatch, "d"), (dev, None), (release, "vm")):
    for t in targets:
        opts = ["-t", t]
        tasks.append((inp, opts, f"{prefix}_{t}.s" if prefix else None))
        if t == "arm64_apple":
            tasks.append((inp, opts + ["--obj"], f"{prefix}.o" if prefix else None))
        elif t == "amd64_sysv":
            tasks.append((inp, opts + ["--obj"], "d_sysv.o" if inp == dispatch else None))
assert len(tasks) == 24, f"expected 24 replay tasks, got {len(tasks)}"
assert sum(ref is not None for _, _, ref in tasks) == 15
jobs = min(os.cpu_count() or 1, 4)

def run_one(item):
    i, (inp, opts, ref) = item
    ref_out = os.path.join(tmp_dir, ref or f"ref_{i}.out")
    san_out = os.path.join(tmp_dir, f"san_{i}.out")
    if ref is None:
        r1 = subprocess.run([qbe, *opts, "-o", ref_out, inp])
        if r1.returncode != 0:
            raise SystemExit(f"FAIL: p122 out/qbe {' '.join(opts)} {inp}")
    r2 = subprocess.run([san_qbe, *opts, "-o", san_out, inp], capture_output=True, text=True)
    if r2.returncode != 0:
        sys.stderr.write(r2.stderr)
        raise SystemExit(f"FAIL: p122 sanitized QBE {' '.join(opts)} {inp}")
    if r2.stderr:
        sys.stderr.write(r2.stderr)
        raise SystemExit(f"FAIL: p122 sanitized QBE {' '.join(opts)} {inp} wrote diagnostics")
    with open(ref_out, "rb") as f1, open(san_out, "rb") as f2:
        if f1.read() != f2.read():
            raise SystemExit(f"FAIL: p122 sanitized QBE {' '.join(opts)} {inp}: output differs from out/qbe")

with ThreadPoolExecutor(max_workers=jobs) as pool:
    list(pool.map(run_one, enumerate(tasks)))
PYEOF
  echo "p122 ASan+UBSan QBE: 24 outputs (3 inputs, 6 targets text, 2 --obj) clean and equal to out/qbe"
fi

echo "PASS: p122_arm64_guarded_dispatch"
