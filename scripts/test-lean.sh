#!/bin/sh
set -eu

# Lean 4 extraction gate (`pionc extract-lean`, SPEC §3.5 / §5.5). Not part of
# verify-all.sh / test-linux.sh: it needs elan with Lean v4.36.0, the
# Aeneas Lean backend (AeneasVerif/aeneas @ 2e3d448828, `backends/lean`) and
# its mathlib build.
#
#   1. translate the packages of tests/lean/extract-pkgs.txt into a throw-away
#      Lake project next to a copy of lean/, and the whole compiler and every
#      package of std, which has to succeed for every function (what it writes
#      for those is not compiled here);
#   2. `lake build` of PionLean, the translations (Pt, Px), the models
#      (tests/lean/models) and the proofs (tests/lean/proofs): 0 errors, and
#      `sorry`, `admit`, `bv_decide` and `native_decide` are rejected;
#      `PionProofs.AuditChecks` runs `PionLean.Audit` on the models and proofs,
#      and `PionProofs.AuditFinds` on faults that it has to find;
#   3. `#print axioms` of every theorem in CheckAxioms.lean: only `propext`,
#      `Classical.choice`, `Quot.sound`;
#   4. every `c_*` of the packages of `run` runs natively, in a process of its
#      own, and translated in Lean, with equal results
#      (tests/lean/heap/{exec,runner}.py);
#   5. the borrow certificate cases (tests/lean/borrow_cert/gen_cases.py) run
#      natively, appended to the kernel, and give the verdicts of the table;
#   6. tests/soundness/run_mutations.sh with PION_SOUNDNESS_LEAN_PROJ set to
#      this project: the contracts of tests/soundness/lean hold, and every
#      mutant of its kernels is rejected in the theorem it names;
#   7. the fingerprint of these inputs (scripts/lean-lock.sh) against
#      tests/lean/inputs.lock; PION_LEAN_STAMP=1 marks a matching lock verified.
#
# usage: sh scripts/test-lean.sh [--build-only|--gates-only] <pionc>
# env:   AENEAS_DIR           existing Aeneas `backends/lean` checkout (default:
#                             clone into $LEAN_WORK/aeneas)
#        LEAN_PACKAGES_SEED   existing `.lake/packages` (mathlib & co. at the
#                             revisions of lean/lake-manifest.json) to copy
#                             instead of `lake exe cache get`
#        LEAN_BUILD_SEED      existing Lake build products (Lake checks traces
#                             against the extracted and handwritten sources)
#        LEAN_SEED_OVERRIDES Lake paths for a seed distributed without Git metadata
#        LEAN_MOVE_SEED      move disposable package and build seeds when set to 1
#        LEAN_LAKE_JOBS      number of Lake build worker threads, if set
#        LEAN_THREADS_PER_JOB per-process `lean -j` threads when LEAN_LAKE_JOBS
#                            is set (default: 1, avoiding N×N oversubscription)
#        LEAN_WORK            work directory (default: a fresh temporary one,
#                             removed on exit)

MODE=all
case "${1:-}" in
  --build-only|--gates-only) MODE=$1; shift ;;
esac
PIONC="${1:?usage: test-lean.sh [--build-only|--gates-only] <pionc>}"
if [ "$MODE" != all ] && [ -z "${LEAN_WORK:-}" ]; then
  echo "FAIL: split invocation requires a persistent LEAN_WORK" >&2
  exit 1
fi
case "$PIONC" in
  /*) ;;
  *) PIONC="$(pwd)/$PIONC" ;;
esac
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
export PATH="${ELAN_HOME:-$HOME/.elan}/bin:$PATH"
clean_work=0
extract_all_pid=""
mut_pid=""
mut_tmp=""
bc_pid=""
bc_started=0
heap_pid=""
heap_started=0
MUT_LEAN_PATH=""
MUT_LD_LIBRARY_PATH=""
MUT_DYLD_LIBRARY_PATH=""
bg_pid=""
if [ -n "${LEAN_WORK:-}" ]; then
  WORK="$LEAN_WORK"
  mkdir -p "$WORK"
else
  WORK=$(mktemp -d)
  clean_work=1
fi
MUT_LOG="$WORK/soundness-mut.log"
BC_OUT="$WORK/borrow_cert"
kill_bg() {
  _kb_pid=$1
  [ -n "$_kb_pid" ] && [ "$_kb_pid" -gt 0 ] 2>/dev/null && [ "$_kb_pid" != "$$" ] || return 0
  kill -TERM "-$_kb_pid" 2>/dev/null || kill -TERM "$_kb_pid" 2>/dev/null || true
  _kb_i=0
  while [ "$_kb_i" -lt 20 ] && { kill -0 "$_kb_pid" 2>/dev/null || kill -0 "-$_kb_pid" 2>/dev/null; }; do
    sleep 0.05
    _kb_i=$((_kb_i + 1))
  done
  if kill -0 "$_kb_pid" 2>/dev/null || kill -0 "-$_kb_pid" 2>/dev/null; then
    kill -KILL "-$_kb_pid" 2>/dev/null || kill -KILL "$_kb_pid" 2>/dev/null || true
  fi
  wait "$_kb_pid" 2>/dev/null || true
}
spawn_bg() {
  # Run each background task in its own process group at POSIX nice +10 (equivalent
  # to `nice -n 10`) so foreground `lake build` keeps priority on shared cores;
  # degrades gracefully if setsid or nice is unavailable or denied.
  _sb_log=$1
  shift
  bg_sig=0
  trap 'bg_sig=130' INT
  trap 'bg_sig=143' TERM
  python3 -I -c 'import os, sys
try:
    os.setsid()
except PermissionError:
    os.setpgid(0, 0)
try:
    if hasattr(os, "nice"):
        os.nice(10)
except OSError:
    pass
os.execvp(sys.argv[1], sys.argv[1:])' "$@" > "$_sb_log" 2>&1 &
  bg_pid=$!
  trap 'exit 130' INT
  trap 'exit 143' TERM
  if [ "$bg_sig" -ne 0 ]; then
    exit "$bg_sig"
  fi
}
start_borrow_cert() {
  bc_started=1
  rm -rf "$BC_OUT"
  python3 -I "$ROOT_DIR/tests/lean/borrow_cert/gen_cases.py" "$BC_OUT"
  cat "$ROOT_DIR/compiler/src/core/borrow_cert_core.pion" "$BC_OUT/native_cases.pion" > "$BC_OUT/main.pion"
  spawn_bg "$BC_OUT/build.log" env PION_CACHE_DIR="$BC_OUT/cas" \
    "$PIONC" build --release -o "$BC_OUT/runner" "$BC_OUT/main.pion"
  bc_pid=$bg_pid
}
start_mutations() {
  QBE_BIN="$(dirname -- "$PIONC")/qbe"
  [ -x "$QBE_BIN" ] || QBE_BIN="$ROOT_DIR/out/qbe"
  mut_tmp=$(mktemp -d "$WORK/mut-tmp.XXXXXXXX")
  spawn_bg "$MUT_LOG" env \
    TMPDIR="$mut_tmp" \
    PION_SOUNDNESS_LEAN_PROJ="$PROJ" \
    ${MUT_LEAN_PATH:+"PION_SOUNDNESS_LEAN_PATH=$MUT_LEAN_PATH"} \
    ${MUT_LD_LIBRARY_PATH:+"PION_SOUNDNESS_LD_LIBRARY_PATH=$MUT_LD_LIBRARY_PATH"} \
    ${MUT_DYLD_LIBRARY_PATH:+"PION_SOUNDNESS_DYLD_LIBRARY_PATH=$MUT_DYLD_LIBRARY_PATH"} \
    sh "$ROOT_DIR/tests/soundness/run_mutations.sh" "$PIONC" "$QBE_BIN"
  mut_pid=$bg_pid
}
start_heap_gate() {
  heap_started=1
  mkdir -p "$HEAP"
  rm -rf "$HEAP/dep" "$HEAP/words"
  rm -f "$HEAP/gate.log" "$HEAP/cside.out" "$HEAP/heapcases.out" "$HEAP/lean.out"
  cat > "$HEAP/gate.sh" <<'EOF'
set -eu
root=$1
pionc=$2
heap=$3
proj=$4
shift 4
cd "$proj"
run_lean() {
  if [ -n "${HEAP_LEAN_PATH:-}" ]; then
    (
      export LEAN_PATH="$HEAP_LEAN_PATH"
      if [ -n "${HEAP_LD_LIBRARY_PATH:-}" ]; then
        export LD_LIBRARY_PATH="$HEAP_LD_LIBRARY_PATH"
      fi
      if [ -n "${HEAP_DYLD_LIBRARY_PATH:-}" ]; then
        export DYLD_LIBRARY_PATH="$HEAP_DYLD_LIBRARY_PATH"
      fi
      exec lean "$1"
    )
  else
    lake env lean "$1"
  fi
}
cside_pid=""
hc_pid=""
stop_lean() {
  if [ -n "${cside_pid:-}" ]; then kill -TERM "$cside_pid" 2>/dev/null || true; fi
  if [ -n "${hc_pid:-}" ]; then kill -TERM "$hc_pid" 2>/dev/null || true; fi
}
trap 'stop_lean; exit 130' INT
trap 'stop_lean; exit 143' TERM
run_lean CSide.lean > "$heap/cside.out" 2>&1 &
cside_pid=$!
run_lean HeapCases.lean > "$heap/heapcases.out" 2>&1 &
hc_pid=$!
cside_rc=0
hc_rc=0
wait "$cside_pid" || cside_rc=$?
cside_pid=""
wait "$hc_pid" || hc_rc=$?
hc_pid=""
if [ "$cside_rc" -ne 0 ] || [ "$hc_rc" -ne 0 ]; then
  [ -s "$heap/cside.out" ] && cat "$heap/cside.out"
  [ -s "$heap/heapcases.out" ] && cat "$heap/heapcases.out"
  echo "FAIL: heap Lean evaluation (CSide rc=$cside_rc, HeapCases rc=$hc_rc)" >&2
  exit 1
fi
cat "$heap/cside.out" "$heap/heapcases.out" > "$heap/lean.out"
PION_CACHE_DIR="$heap/cas" python3 -I "$root/tests/lean/heap/runner.py" "$pionc" "$heap" "$heap/lean.out" "$@"

mkdir -p "$heap/neg/dep/src" "$heap/neg/root/src"
# A package that is only imported is part of the program too, with all that C can call in it.
printf '[package]\nname = "dep"\nversion = "0.1.0"\n' > "$heap/neg/dep/pion.toml"
printf 'extern "C" fn size(xs : Array[Int]) -> Int = "dep_size" { xs.length() }\npub fn one() -> Int { 1 }\n' > "$heap/neg/dep/src/lib.pion"
printf '[package]\nname = "root"\nversion = "0.1.0"\n\n[dependencies]\ndep = { path = "../dep" }\n' > "$heap/neg/root/pion.toml"
printf 'import "dep"\nfn two() -> Int { dep::one() + 1 }\n' > "$heap/neg/root/src/lib.pion"
"$pionc" extract-lean --pkg root --out "$heap/dep" "$heap/neg/root" > /dev/null
grep -rqF 'Px.dep.size.export' "$heap/dep/Px" || { echo "FAIL: C cannot call dep::size" >&2; exit 1; }
# Each of two packages that do not know of each other has the comparison it needs.
for dep in dep_p:DepP dep_q:DepQ; do
  grep -rqF -- "\"implfn:==|Array[Int]|${dep%:*}|equal\"" "$proj/Px/${dep#*:}" || { echo "FAIL: $dep has no == of Array[Int]" >&2; exit 1; }
done
for f in 'two words:Two words' '代码:代码' "a»b:A'bb"; do
  printf 'fn at() -> Int { 1 }\n' > "$heap/neg/${f%:*}.pion"
  "$pionc" extract-lean --out "$heap/words" "$heap/neg/${f%:*}.pion" > /dev/null
  grep -qxF "import Px.«${f#*:}».M0" "$heap/words/Px/${f#*:}.lean" || { echo "FAIL: import of the file ${f%:*}.pion" >&2; exit 1; }
done
# What nothing can run: the type of a number is part of what a conversion is, C has no value of a
# type without any, and it may call the functions that it knows by name.
for want in '"as(Int) -> Double"' '"as(UInt) -> Double"' '"Pion.Embed const:heap_forms::ES(' '"Pion.Embed const:heap_forms::EV(' \
  'Rt.never : PionM Pt.heap_forms.Void' 'Rt.never : PionM Pt.heap_forms.Dead' \
  'Px.heap_forms.cb_plain.export false' 'Px.heap_forms.cb_any.export true'; do
  grep -rqF -- "$want" "$proj/Px/HeapForms" "$proj/Px/HeapForms.lean" || { echo "FAIL: heap_forms has no $want" >&2; exit 1; }
done
EOF
  spawn_bg "$HEAP/gate.log" env \
    ${MUT_LEAN_PATH:+"HEAP_LEAN_PATH=$MUT_LEAN_PATH"} \
    ${MUT_LD_LIBRARY_PATH:+"HEAP_LD_LIBRARY_PATH=$MUT_LD_LIBRARY_PATH"} \
    ${MUT_DYLD_LIBRARY_PATH:+"HEAP_DYLD_LIBRARY_PATH=$MUT_DYLD_LIBRARY_PATH"} \
    sh -eu "$HEAP/gate.sh" "$ROOT_DIR" "$PIONC" "$HEAP" "$PROJ" $RUN_PKGS
  heap_pid=$bg_pid
}
run_lake_build() {
  _lb_log=$1
  _lb_status=$2
  shift 2
  : > "$_lb_status"
  (
    # Lake uses Lean's thread pool (LEAN_NUM_THREADS) for parallel module builds;
    # child `lean` processes are capped separately via weakLeanArgs -j above.
    if [ -n "${LEAN_LAKE_JOBS:-}" ]; then
      export LEAN_NUM_THREADS="$LEAN_LAKE_JOBS"
    fi
    rc=0
    lake build "$@" || rc=$?
    printf '%s\n' "$rc" > "$_lb_status"
  ) 2>&1 | tee "$_lb_log"
  _lb_rc=$(cat "$_lb_status")
  [ -n "$_lb_rc" ] || _lb_rc=1
  if [ "$_lb_rc" -ne 0 ] || grep -q '^error' "$_lb_log"; then
    echo "FAIL: lake build $* (rc=$_lb_rc)" >&2
    exit 1
  fi
  if grep -q "declaration uses .sorry" "$_lb_log"; then
    echo "FAIL: a declaration uses sorry" >&2
    exit 1
  fi
}
cleanup() {
  rc=$?
  trap - EXIT INT TERM
  kill_bg "${mut_pid:-}"
  mut_pid=""
  if [ -n "${heap_pid:-}" ]; then
    kill_bg "$heap_pid"
    heap_pid=""
    if [ "$rc" -ne 0 ] && [ -s "$HEAP/gate.log" ]; then
      echo "=== heap gate.log ===" >&2
      cat "$HEAP/gate.log" >&2
    fi
  fi
  if [ -n "${bc_pid:-}" ]; then
    kill_bg "$bc_pid"
    bc_pid=""
    if [ "$rc" -ne 0 ] && [ -s "$BC_OUT/build.log" ]; then
      echo "=== borrow_cert build.log ===" >&2
      cat "$BC_OUT/build.log" >&2
    fi
  fi
  kill_bg "${extract_all_pid:-}"
  extract_all_pid=""
  if [ -n "${mut_tmp:-}" ]; then
    rm -rf "$mut_tmp"
    mut_tmp=""
  fi
  if [ "${clean_work:-0}" = 1 ]; then
    rm -rf "$WORK"
  fi
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
PROJ="$WORK/proj"
AENEAS_REV=2e3d448828
HEAP="$WORK/heap"
RUN_PKGS=$(sed -n "s|^run |$ROOT_DIR/|p" "$ROOT_DIR/tests/lean/extract-pkgs.txt")

LIBS="Models PionProofs Pt Px HeapExec"

if [ "$MODE" != --gates-only ]; then

echo "=== Lake project in $PROJ ==="
rm -rf "$PROJ"
mkdir -p "$PROJ/.deps" "$PROJ/.lake"
(cd "$ROOT_DIR/lean" && tar -cf - --exclude .lake --exclude .deps .) | (cd "$PROJ" && tar -xf -)
if [ -z "${AENEAS_DIR:-}" ]; then
  if [ ! -d "$WORK/aeneas/.git" ]; then
    git clone -q https://github.com/AeneasVerif/aeneas.git "$WORK/aeneas"
  fi
  git -C "$WORK/aeneas" checkout -q "$AENEAS_REV"
  AENEAS_DIR="$WORK/aeneas/backends/lean"
fi
ln -sfn "$AENEAS_DIR" "$PROJ/.deps/aeneas"
copy_seed() {
  if [ "${LEAN_MOVE_SEED:-0}" = 1 ]; then
    mv "$1" "$2"
    return
  fi
  cp -R --reflink=auto "$1" "$2" 2>/dev/null ||
    cp -Rc "$1" "$2" 2>/dev/null || cp -R "$1" "$2"
}
if [ -n "${LEAN_PACKAGES_SEED:-}" ]; then
  copy_seed "$LEAN_PACKAGES_SEED" "$PROJ/.lake/packages"
  if [ -n "${LEAN_SEED_OVERRIDES:-}" ]; then
    cp "$LEAN_SEED_OVERRIDES" "$PROJ/.lake/package-overrides.json"
  fi
else
  # Cache only the transitive imports of the Lean and Aeneas modules used here.
  MATHLIB_IMPORTS=$(find "$AENEAS_DIR/Aeneas" "$PROJ/PionLean" "$ROOT_DIR/tests/lean" \
    -name '*.lean' -exec awk '/^(public )?(meta )?import Mathlib(\.|[[:space:]]|$)/ {
      for (i = 2; i <= NF; i++) if ($i ~ /^Mathlib(\.|$)/) print $i
    }' {} + | sort -u)
  [ -n "$MATHLIB_IMPORTS" ]
  (cd "$PROJ" && lake exe cache get $MATHLIB_IMPORTS)
fi
if [ -n "${LEAN_BUILD_SEED:-}" ]; then
  copy_seed "$LEAN_BUILD_SEED" "$PROJ/.lake/build"
fi

echo "=== [1/7] pionc extract-lean ==="
cd "$PROJ"
sh "$ROOT_DIR/tests/lean/heap/extract.sh" "$PIONC" "$HEAP"
mv "$HEAP/check/Pt" "$HEAP/check/Px" "$PROJ/"
# `--only` keeps all that has the name in the source and what that reaches, and refuses a name that nothing has.
"$PIONC" extract-lean --only heap_cases::c_long_tables --out "$HEAP/only" "$ROOT_DIR/tests/lean/heap/heap_cases"
grep -q '^def Px.heap_cases.c_long_tables ' "$HEAP/only/Px/HeapCases/M0.lean"
# While C runs it can call any `extern "C" fn` of the program.
"$PIONC" extract-lean --only heap_cases::from_c --out "$HEAP/from_c" "$ROOT_DIR/tests/lean/heap/heap_cases"
"$PIONC" extract-lean --only heap_cases::plus_1 --only heap_cases::Sq::area --out "$HEAP/same" "$ROOT_DIR/tests/lean/heap/heap_cases"
if grep -q '^def Px.heap_cases.c_zig_names ' "$HEAP"/only/Px/HeapCases/M*.lean ||
  ! grep -q '^def Px.heap_cases.plus_1 ' "$HEAP/same/Px/HeapCases/M0.lean" ||
  ! grep -qF 'def Px.heap_cases.plus_1.«let».init ' "$HEAP/same/Px/HeapCases/M0.lean" ||
  ! grep -qF 'def Px.heap_cases.«Shape for Sq».area ' "$HEAP/same/Px/HeapCases/M0.lean" ||
  ! grep -qF 'Px.heap_cases.on_locks.export' "$HEAP/from_c/Px/HeapCases.lean" ||
  "$PIONC" extract-lean --only heap_cases::no_such_name --out "$HEAP/none" "$ROOT_DIR/tests/lean/heap/heap_cases" 2>/dev/null ||
  "$PIONC" extract-lean --only heap_cases::plus_1::let --out "$HEAP/none" "$ROOT_DIR/tests/lean/heap/heap_cases" 2>/dev/null ||
  [ -e "$HEAP/none" ]; then
  echo "FAIL: extract-lean --only" >&2
  exit 1
fi
python3 -I "$ROOT_DIR/tests/lean/heap/exec.py" "$ROOT_DIR" "$HEAP/run" "$PROJ" $RUN_PKGS
spawn_bg "$WORK/extract-all.log" \
  sh -eu -c 'cd "$1" && "$2" extract-lean --out "$3" compiler/src/core compiler/src/cli && for p in std/*/; do "$2" extract-lean --out "$3" "$p"; done' \
  _ "$ROOT_DIR" "$PIONC" "$HEAP/all"
extract_all_pid=$bg_pid
cp -R "$ROOT_DIR/tests/lean/models" "$PROJ/Models"
cp -R "$ROOT_DIR/tests/lean/proofs" "$PROJ/PionProofs"
for lib in $LIBS; do
  printf '\nlean_lib %s where\n  globs := #[.submodules `%s]\n' "$lib" "$lib" >> "$PROJ/lakefile.lean"
done
if [ -n "${LEAN_LAKE_JOBS:-}" ]; then
  lean_threads="${LEAN_THREADS_PER_JOB:-1}"
  case "$lean_threads" in
    ''|*[!0-9]*|0) echo "FAIL: invalid LEAN_THREADS_PER_JOB: $lean_threads" >&2; exit 1 ;;
  esac
  # Pass -j via weakLeanArgs (excluded from Lake traces) so each child `lean`
  # caps its own thread pool without invalidating cached .olean artifacts.
  python3 -I - "$PROJ/lakefile.lean" "$lean_threads" <<'PYEOF'
import sys
path, thr = sys.argv[1], sys.argv[2]
txt = open(path).read()
needle = "package «pionlean» where\n"
assert needle in txt, "package «pionlean» where not found in lakefile.lean"
txt = txt.replace(needle, needle + f'  weakLeanArgs := #["-j", "{thr}"]\n', 1)
open(path, "w").write(txt)
PYEOF
fi
if grep -rnwE "sorry|admit|bv_decide|native_decide" "$PROJ/PionProofs" >/dev/null; then
  echo "FAIL: tests/lean/proofs must not use sorry / admit / bv_decide / native_decide" >&2
  exit 1
fi

# The axiom gate runs this module below and validates its output.
mv "$PROJ/PionProofs/CheckAxioms.lean" "$PROJ/CheckAxioms.lean"

if [ "$MODE" != --build-only ]; then
  # Overlap borrow_cert native build with Lake builds and [3/7].
  start_borrow_cert
  echo "=== [2/7] lake build PionLean PionLean.Refine PionLean.Sem.Rt HeapExec, then Models PionProofs Pt Px ==="
  run_lake_build "$WORK/build-pionlean.log" "$WORK/build-pionlean.status" \
    PionLean PionLean.Refine PionLean.Sem.Rt HeapExec
  # Read the environment once after PionLean and HeapExec .oleans are finished
  # so background Lean gates invoke `lean` directly without calling `lake env`
  # while `lake build Models PionProofs Pt Px` writes `.lake/`.
  MUT_ENV_FILE="$WORK/mut-lean.env"
  rm -f "$MUT_ENV_FILE"
  lake env sh -c 'printf "%s\n%s\n%s\n" "${LEAN_PATH-}" "${LD_LIBRARY_PATH-}" "${DYLD_LIBRARY_PATH-}" > "$1"' _ "$MUT_ENV_FILE"
  {
    IFS= read -r MUT_LEAN_PATH || true
    IFS= read -r MUT_LD_LIBRARY_PATH || true
    IFS= read -r MUT_DYLD_LIBRARY_PATH || true
  } < "$MUT_ENV_FILE"
  rm -f "$MUT_ENV_FILE"
  [ -n "$MUT_LEAN_PATH" ] || { echo "FAIL: lake env returned empty LEAN_PATH" >&2; exit 1; }
  start_mutations
  start_heap_gate
  run_lake_build "$WORK/build.log" "$WORK/build.status" Models PionProofs Pt Px
else
  echo "=== [2/7] lake build PionLean $LIBS ==="
  run_lake_build "$WORK/build.log" "$WORK/build.status" PionLean $LIBS
fi
echo "lake build: exit 0, 0 errors"
ea_rc=0
wait "$extract_all_pid" || ea_rc=$?
extract_all_pid=""
if [ "$ea_rc" -ne 0 ]; then
  cat "$WORK/extract-all.log" >&2
  echo "FAIL: pionc extract-lean of the compiler and std" >&2
  exit 1
fi
rm -rf "$HEAP/all"

echo "=== [3/7] #print axioms ==="
set +e
if [ -n "${MUT_LEAN_PATH:-}" ]; then
  AXIOMS_OUT=$(
    export LEAN_PATH="$MUT_LEAN_PATH"
    if [ -n "${MUT_LD_LIBRARY_PATH:-}" ]; then
      export LD_LIBRARY_PATH="$MUT_LD_LIBRARY_PATH"
    fi
    if [ -n "${MUT_DYLD_LIBRARY_PATH:-}" ]; then
      export DYLD_LIBRARY_PATH="$MUT_DYLD_LIBRARY_PATH"
    fi
    lean CheckAxioms.lean 2>&1
  )
else
  AXIOMS_OUT=$(lake env lean CheckAxioms.lean 2>&1)
fi
RC=$?
set -e
printf '%s\n' "$AXIOMS_OUT"
if [ "$RC" -ne 0 ]; then
  echo "FAIL: CheckAxioms.lean (rc=$RC)" >&2
  exit 1
fi
EXPECTED_THMS=$(grep -c '^#print axioms' "$PROJ/CheckAxioms.lean")
printf '%s\n' "$AXIOMS_OUT" | python3 -c '
import re, sys
text = sys.stdin.read()
expected = int(sys.argv[1])
allowed = {"propext", "Classical.choice", "Quot.sound"}
found = re.findall(r"^\x27([^\x27]+)\x27 depends on axioms: \[([^\]]*)\]", text, re.M)
free = re.findall(r"^\x27([^\x27]+)\x27 does not depend on any axioms", text, re.M)
bad = [(n, sorted(set(a.replace(",", " ").split()) - allowed)) for n, a in found
       if set(a.replace(",", " ").split()) - allowed]
if bad or len(found) + len(free) != expected:
    print("FAIL: axioms: non-standard=%r, checked %d of %d" % (bad, len(found) + len(free), expected), file=sys.stderr)
    sys.exit(1)
print("axioms: %d theorems, only propext / Classical.choice / Quot.sound" % expected)
' "$EXPECTED_THMS"

fi

if [ "$MODE" = --build-only ]; then
  sh "$ROOT_DIR/scripts/lean-lock.sh" "$PIONC" --print > "$PROJ/built-fingerprint"
  echo "PASS: test-lean --build-only"
  exit 0
fi
if [ "$MODE" = --gates-only ]; then
  FP=$(sh "$ROOT_DIR/scripts/lean-lock.sh" "$PIONC" --print)
  if [ ! -f "$PROJ/built-fingerprint" ] || [ "$FP" != "$(cat "$PROJ/built-fingerprint")" ]; then
    echo "FAIL: --gates-only needs --build-only on the same inputs" >&2
    exit 1
  fi
fi

cd "$PROJ"
if [ "$MODE" = --gates-only ]; then
  start_mutations
fi
echo "=== [4–5/7] native against Lean, and the borrow certificate cases ==="
if [ "$bc_started" -eq 0 ]; then
  start_borrow_cert
fi
if [ "$heap_started" -eq 0 ]; then
  start_heap_gate
fi
bc_rc=0
wait "$bc_pid" || bc_rc=$?
bc_pid=""
if [ "$bc_rc" -ne 0 ]; then
  [ -s "$BC_OUT/build.log" ] && cat "$BC_OUT/build.log" >&2
  echo "FAIL: borrow certificate build (rc=$bc_rc)" >&2
  exit "$bc_rc"
fi
"$BC_OUT/runner" > "$BC_OUT/native.out"
if ! diff -u "$BC_OUT/expected.out" "$BC_OUT/native.out"; then
  echo "FAIL: borrow certificate verdicts differ from tests/lean/borrow_cert/gen_cases.py" >&2
  exit 1
fi
echo "borrow_cert: $(wc -l < "$BC_OUT/expected.out" | tr -d ' ') cases equal the expected verdicts"
heap_rc=0
wait "$heap_pid" || heap_rc=$?
heap_pid=""
[ -s "$HEAP/gate.log" ] && cat "$HEAP/gate.log"
if [ "$heap_rc" -ne 0 ]; then
  echo "FAIL: heap gate (rc=$heap_rc)" >&2
  exit "$heap_rc"
fi

echo "=== [6/7] soundness mutation gate ==="
mut_rc=0
wait "$mut_pid" || mut_rc=$?
mut_pid=""
if [ -n "${mut_tmp:-}" ]; then
  rm -rf "$mut_tmp"
  mut_tmp=""
fi
cat "$MUT_LOG"
if [ "$mut_rc" -ne 0 ]; then
  echo "FAIL: soundness mutation gate (rc=$mut_rc)" >&2
  exit "$mut_rc"
fi
# The inputs just built and proved, against tests/lean/inputs.lock: with
# PION_LEAN_STAMP=1 a matching lock becomes `status verified` (commit it).
if [ "${PION_LEAN_STAMP:-0}" = 1 ]; then
  sh "$ROOT_DIR/scripts/lean-lock.sh" "$PIONC" --stamp
else
  FP=$(sh "$ROOT_DIR/scripts/lean-lock.sh" "$PIONC" --print)
  LOCKED=$(sed -n 's/^sha256 //p' "$ROOT_DIR/tests/lean/inputs.lock")
  echo "Lean inputs fingerprint: $FP (tests/lean/inputs.lock: $LOCKED)"
fi
echo "PASS: test-lean"
