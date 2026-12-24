#!/bin/sh
set -eu

# Lean 4 extraction gate (`pionc extract-lean`, SPEC §3.5 / §5.5). Not part of
# verify-all.sh / test-linux.sh: it needs elan with Lean v4.36.0-rc2, the
# Aeneas Lean backend (AeneasVerif/aeneas @ 1dc8ad31b1, `backends/lean`) and
# its mathlib build.
#
#   1. extract the packages of tests/lean/extract-pkgs.txt (vlib,
#      tests/lean/{algos,codec,captable}, tests/lean/diff/diff_cases, tools/qbe_tv
#      (the QBE translation validator), tests/lean/pr3_soundness, the borrow
#      and region certificate kernels under compiler/src/core) into a
#      throw-away Lake project next to a copy of lean/;
#   2. `lake build PionLean` and the extracted libraries (0 errors);
#   3. `lake build PionProofs`: tests/lean/proofs (`sorry`, `admit`, `bv_decide`
#      and `native_decide` are rejected);
#   4. `lake env lean tests/lean/Eval.lean`: `#eval` of extracted functions
#      (loops included) against the native results of the same Pion code;
#   5. `#print axioms` of every theorem in CheckAxioms.lean: only `propext`,
#      `Classical.choice`, `Quot.sound`;
#   6. differential gate: every `c_*` of tests/lean/diff/diff_cases runs natively
#      (one process per case; only SIGABRT counts as a trap) and in Lean, and
#      `diff -u` of the two outputs must be empty; the borrow certificate cases
#      (tests/lean/borrow_cert/gen_cases.py, generated into the work directory)
#      run natively (appended to the kernel) and in Lean, and each output must
#      equal the verdicts written in the table;
#   6b. tests/soundness/run_mutations.sh with PION_SOUNDNESS_LEAN_PROJ set to
#      this project: the Lean contracts of tests/soundness/verify hold, and
#      every Lean mutant of them is rejected in the theorem it names;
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
if [ -n "${LEAN_WORK:-}" ]; then
  WORK="$LEAN_WORK"
  mkdir -p "$WORK"
else
  WORK=$(mktemp -d)
  trap 'rm -rf "$WORK"' EXIT
fi
PROJ="$WORK/proj"
AENEAS_REV=1dc8ad31b1
BC_OUT="$WORK/borrow_cert"

if [ "$MODE" != --gates-only ]; then

echo "=== [1/7] Lake project in $PROJ ==="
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

echo "=== [2/7] pionc extract-lean ==="
cd "$PROJ"
for pkg in $(grep -v '^#' "$ROOT_DIR/tests/lean/extract-pkgs.txt"); do
  set +e
  EXTRACT_JSON=$("$PIONC" extract-lean --json --out "$PROJ" "$ROOT_DIR/$pkg" 2>&1)
  RC=$?
  set -e
  echo "$pkg -> $EXTRACT_JSON"
  if [ "$RC" -ne 0 ]; then
    echo "FAIL: pionc extract-lean $pkg (rc=$RC)" >&2
    exit 1
  fi
done
for m in Vlib Algos Codec Captable DiffCases QbeTv Pr3Dep Pr3Soundness BorrowCertCore RegionCertCore; do
  for f in Types Funs FunsExternal FunsExternal_Template; do
    if [ ! -f "$PROJ/$m/$f.lean" ]; then
      echo "FAIL: missing $m/$f.lean" >&2
      exit 1
    fi
  done
done
mkdir -p "$PROJ/PionProofs"
cp "$ROOT_DIR"/tests/lean/proofs/*.lean "$PROJ/PionProofs/"
cp "$ROOT_DIR/tests/lean/Eval.lean" "$PROJ/Eval.lean"
cp "$ROOT_DIR/tests/lean/diff/DiffEval.lean" "$PROJ/DiffEval.lean"
cp "$ROOT_DIR/tests/lean/pr3_soundness/Eval.lean" "$PROJ/Pr3Eval.lean"
rm -rf "$BC_OUT"
python3 -I "$ROOT_DIR/tests/lean/borrow_cert/gen_cases.py" "$BC_OUT"
cp "$BC_OUT/BorrowCertEval.lean" "$PROJ/BorrowCertEval.lean"
for lib in Vlib Algos Codec Captable DiffCases QbeTv Pr3Dep Pr3Soundness BorrowCertCore RegionCertCore PionProofs; do
  printf '\nlean_lib %s where\n  globs := #[.submodules `%s]\n' "$lib" "$lib" >> "$PROJ/lakefile.lean"
done
if grep -rnwE "sorry|admit|bv_decide|native_decide" "$PROJ/PionProofs" >/dev/null; then
  echo "FAIL: tests/lean/proofs must not use sorry / admit / bv_decide / native_decide" >&2
  exit 1
fi

# The axiom gate runs this module below and validates its output.
mv "$PROJ/PionProofs/CheckAxioms.lean" "$PROJ/CheckAxioms.lean"

echo "=== [3–4/7] lake build PionLean, extracted libraries and PionProofs ==="
: > "$WORK/build.status"
(
  # This Lake release uses Lean's task manager and does not accept -j.
  if [ -n "${LEAN_LAKE_JOBS:-}" ]; then
    export LEAN_NUM_THREADS="$LEAN_LAKE_JOBS"
  fi
  rc=0
  lake build PionLean Vlib Algos Codec Captable DiffCases QbeTv Pr3Dep Pr3Soundness BorrowCertCore RegionCertCore PionProofs || rc=$?
  printf '%s\n' "$rc" > "$WORK/build.status"
) 2>&1 | tee "$WORK/build.log"
RC=$(cat "$WORK/build.status")
[ -n "$RC" ] || RC=1
if [ "$RC" -ne 0 ] || grep -q '^error' "$WORK/build.log"; then
  echo "FAIL: lake build of the extracted packages / proofs (rc=$RC)" >&2
  exit 1
fi
if grep -q "declaration uses .sorry" "$WORK/build.log"; then
  echo "FAIL: a declaration uses sorry" >&2
  exit 1
fi
echo "lake build (extracted libraries, PionProofs): exit 0, 0 errors"

echo "=== [6/7] #print axioms ==="
set +e
AXIOMS_OUT=$(lake env lean CheckAxioms.lean 2>&1)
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
DIFF_DIR="$ROOT_DIR/tests/lean/diff"
DIFF_OUT="$WORK/diff"
PR3_DIR="$ROOT_DIR/tests/lean/pr3_soundness"
PR3_OUT="$WORK/pr3"
rm -rf "$DIFF_OUT" "$PR3_OUT"
mkdir -p "$DIFF_OUT" "$PR3_OUT"
PION_CACHE_DIR="$DIFF_OUT/cas" "$PIONC" build --release -o "$DIFF_OUT/runner" "$DIFF_DIR/native_runner" > "$DIFF_OUT/build.log" 2>&1 &
diff_pid=$!
PION_CACHE_DIR="$PR3_OUT/cas" "$PIONC" build --release -o "$PR3_OUT/runner" "$PR3_DIR/native_runner" > "$PR3_OUT/build.log" 2>&1 &
pr3_pid=$!

echo "=== [5/7] batched Lean eval ==="
python3 - "$PROJ" <<'PYEOF'
import sys
from pathlib import Path

proj = Path(sys.argv[1])
cases = ("Eval", "DiffEval", "Pr3Eval", "BorrowCertEval")
imports = {}
bodies = []
for module in cases:
    lines = []
    for line in (proj / (module + ".lean")).read_text().splitlines():
        if line.startswith("import "):
            imports[line] = None
        else:
            lines.append(line)
    bodies.append((module, "\n".join(lines)))

combined = list(imports)
for module, body in bodies:
    combined += [f"namespace Batch{module}",
                 f'#eval IO.println "BEGIN {module}"', body,
                 f'#eval IO.println "END {module}"', f"end Batch{module}"]
(proj / "AllEvalCases.lean").write_text("\n".join(combined) + "\n")
PYEOF

eval_rc=0
lake env lean AllEvalCases.lean > "$WORK/eval.log" 2>&1 || eval_rc=$?
build_rc=0
wait "$diff_pid" || build_rc=1
wait "$pr3_pid" || build_rc=1
if [ "$build_rc" != 0 ]; then
  cat "$DIFF_OUT/build.log" "$PR3_OUT/build.log" >&2
  exit 1
fi
if [ "$eval_rc" != 0 ]; then
  cat "$WORK/eval.log" >&2
  exit 1
fi

python3 - "$WORK/eval.log" "$DIFF_OUT" "$PR3_OUT" "$BC_OUT" <<'PYEOF'
import sys
from pathlib import Path

log, diff, pr3, borrow = map(Path, sys.argv[1:])
lines = log.read_text().splitlines(keepends=True)
for module, dest in (("Eval", None), ("DiffEval", diff), ("Pr3Eval", pr3), ("BorrowCertEval", borrow)):
    start = lines.index(f"BEGIN {module}\n") + 1
    end = lines.index(f"END {module}\n", start)
    out = "".join(lines[start:end])
    if dest is None:
        print(out, end="")
        if "error" in out or "FAIL" in out:
            sys.exit("FAIL: Eval.lean")
    else:
        (dest / "lean.out").write_text(out)
PYEOF

echo "=== [7/7] native vs Lean differential ==="
sed -n 's/^pub fn c_\([a-z0-9_]*\)().*/\1/p' "$DIFF_DIR/diff_cases/src/lib.pion" > "$DIFF_OUT/cases"
sed -n 's/^  if name == "\([a-z0-9_]*\)" {$/\1/p' "$DIFF_DIR/native_runner/src/main.pion" > "$DIFF_OUT/cases.native"
sed -n 's/^  report "\([a-z0-9_]*\)" .*/\1/p' "$DIFF_DIR/DiffEval.lean" > "$DIFF_OUT/cases.lean"
cmp "$DIFF_OUT/cases" "$DIFF_OUT/cases.native"
cmp "$DIFF_OUT/cases" "$DIFF_OUT/cases.lean"
CASES=$(wc -l < "$DIFF_OUT/cases" | tr -d ' ')
if [ "$CASES" -lt 40 ]; then
  echo "FAIL: only $CASES differential cases" >&2
  exit 1
fi
: > "$DIFF_OUT/native.out"
while IFS= read -r c; do
  set +e
  V=$("$DIFF_OUT/runner" "$c" 2>/dev/null)
  RC=$?
  set -e
  case "$RC" in
    0) printf '%s\n' "$V" >> "$DIFF_OUT/native.out" ;;
    134) printf '%s: TRAP\n' "$c" >> "$DIFF_OUT/native.out" ;;
    *)
      echo "FAIL: native case $c exited with $RC (neither a value nor a panic)" >&2
      exit 1
      ;;
  esac
done < "$DIFF_OUT/cases"

if ! diff -u "$DIFF_OUT/native.out" "$DIFF_OUT/lean.out"; then
  echo "FAIL: native and Lean disagree" >&2
  exit 1
fi
TRAPS=$(grep -c ': TRAP$' "$DIFF_OUT/native.out")
echo "differential: $CASES cases ($TRAPS traps), diff -u exit 0"

echo "=== [7b/7] PR-3 soundness differential & negative extraction checks ==="
sed -n 's/^pub fn \(c_[a-z0-9_]*\)().*/\1/p' "$PR3_DIR/src/lib.pion" > "$PR3_OUT/cases"
: > "$PR3_OUT/native.out"
while IFS= read -r c; do
  set +e
  V=$("$PR3_OUT/runner" "$c" 2>/dev/null)
  RC=$?
  set -e
  case "$RC" in
    0) printf '%s\n' "$V" >> "$PR3_OUT/native.out" ;;
    134) printf '%s: TRAP\n' "$c" >> "$PR3_OUT/native.out" ;;
    *)
      echo "FAIL: pr3 native case $c exited with $RC" >&2
      exit 1
      ;;
  esac
done < "$PR3_OUT/cases"

# NOTE: l_25..l_29 are Lean-only extraction/eval regressions; all 25 `c_*` cases
# (incl. c_13=21, c_18=1241, c_20=10, c_22=1) are directly diffed Native == Lean.
cp "$PR3_OUT/native.out" "$PR3_OUT/native_cmp.out"
grep -vE '^l_' "$PR3_OUT/lean.out" > "$PR3_OUT/lean_cmp.out"
if ! diff -u "$PR3_OUT/native_cmp.out" "$PR3_OUT/lean_cmp.out"; then
  echo "FAIL: pr3_soundness native and Lean disagree" >&2
  exit 1
fi
for expect in \
  'c_20_default_ref_prior_param: OK 10' \
  'l_25_opt_param_default_ref: OK 7' \
  'l_26_generic_map_eq_transitive: OK 1' \
  'l_27_loop_helper_tparam_shadow: OK 15' \
  'l_28_nested_loop_helper_tparam_shadow: OK 4' \
  'l_29_generic_map_product_key_eq: OK 1'; do
  if ! grep -qx "$expect" "$PR3_OUT/lean.out"; then
    echo "FAIL: missing expected Lean eval line: $expect" >&2
    exit 1
  fi
done
for neg in neg_sb_write_char neg_raw_byte; do
  set +e
  NEG_OUT=$("$PIONC" extract-lean --json --out "$PR3_OUT/$neg" "$PR3_DIR/$neg" 2>&1)
  NEG_RC=$?
  set -e
  if [ "$NEG_RC" -eq 0 ] || ! printf '%s' "$NEG_OUT" | grep -q 'E_EXTRACT_UNSUPPORTED'; then
    echo "FAIL: expected E_EXTRACT_UNSUPPORTED for $neg (rc=$NEG_RC): $NEG_OUT" >&2
    exit 1
  fi
done
echo "pr3_soundness: $(wc -l < "$PR3_OUT/cases" | tr -d ' ') cases + 2 negative checks passed"

echo "=== [7c/7] borrow certificate cases: native and Lean against the expected verdicts ==="
cat "$ROOT_DIR/compiler/src/core/borrow_cert_core.pion" "$BC_OUT/native_cases.pion" > "$BC_OUT/main.pion"
PION_CACHE_DIR="$BC_OUT/cas" "$PIONC" build --release -o "$BC_OUT/runner" "$BC_OUT/main.pion"
"$BC_OUT/runner" > "$BC_OUT/native.out"

if ! diff -u "$BC_OUT/expected.out" "$BC_OUT/native.out"; then
  echo "FAIL: native borrow certificate verdicts differ from tests/lean/borrow_cert/gen_cases.py" >&2
  exit 1
fi
if ! diff -u "$BC_OUT/expected.out" "$BC_OUT/lean.out"; then
  echo "FAIL: Lean borrow certificate verdicts differ from tests/lean/borrow_cert/gen_cases.py" >&2
  exit 1
fi
echo "borrow_cert: $(wc -l < "$BC_OUT/expected.out" | tr -d ' ') cases, native and Lean equal the expected verdicts"

echo "=== [7d/7] soundness mutation gate with its Lean tier ==="
# tests/soundness/run_mutations.sh against this Lake project: Spec.lean proves
# the base kernels of tests/soundness/verify, and each Lean mutant must fail in
# the theorem it names (the other chains run too; test-linux.sh runs them
# without Lean).
QBE_BIN="$(dirname -- "$PIONC")/qbe"
[ -x "$QBE_BIN" ] || QBE_BIN="$ROOT_DIR/out/qbe"
PION_SOUNDNESS_LEAN_PROJ="$PROJ" sh "$ROOT_DIR/tests/soundness/run_mutations.sh" "$PIONC" "$QBE_BIN"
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
