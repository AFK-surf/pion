#!/bin/sh
# End-to-end verification for batched, parallel `pionc test --target wasm32`:
#   1. A small package mixing passing tests, module-level state mutations
#      (each test must see fresh linear memory / globals), `panic`, failed
#      assertions, Wasm traps (divide by zero), out-of-bounds panics and stdout
#      lines that imitate batch receipts gives byte-identical stdout, identical
#      stderr (modulo JS stack frames) and exit codes for `--jobs 1`,
#      `--jobs 4` and the per-test-process reference (`PION_TEST_ISOLATE=1`),
#      in text and `--json` mode. The same tests plus 120 generated ones (a
#      130-test package) give identical `--jobs 1` / `--jobs 4` results that
#      agree with the small package's reference on the shared tests.
#   2. The batched run really batches: `min(jobs, ceil(tests / 64))` Node
#      processes (1 for the small package), with no per-test re-runs.
#   3. `--no-run` and direct `node pion_wasm_rt.mjs <wasm> <idx>` are unchanged.
#   4. A batch process killed mid-run (and a continuation killed before its
#      first receipt) loses no test: unreported tests are re-run one by one and
#      the results stay identical to the uninterrupted run.
#
# Usage: sh tests/e2e/wasm_test_batch/run_e2e.sh <pionc>
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  *) PIONC="$(CDPATH= cd -- "$(dirname -- "$PIONC")" && pwd)/$(basename -- "$PIONC")" ;;
esac
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)

if ! command -v node >/dev/null 2>&1; then
  echo "NOTE: node not found; skipping wasm_test_batch E2E"
  exit 0
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

fail() {
  echo "FAIL (wasm_test_batch): $*" >&2
  exit 1
}

RT="$ROOT_DIR/runtime/pion_wasm_rt.mjs"
export PION_CACHE_DIR="$TMP_DIR/cas"
mkdir -p "$PION_CACHE_DIR"
unset PION_TEST_ISOLATE || true

PKG="$TMP_DIR/pkg"
SMALL_PKG="$TMP_DIR/small_pkg"
mkdir -p "$PKG" "$SMALL_PKG"
cat > "$TMP_DIR/head.pion" <<'EOF'
let counter : Array[Int] = []

let seen : Map[String, Int] = Map([])

fn bump() -> Int {
  counter.push(1)
  counter.length()
}

fn div(a : Int, b : Int) -> Int {
  a / b
}

test "pass_a" {
  if 1 + 1 != 2 {
    panic("math")
  }
}

test "state_1" {
  if bump() != 1 {
    panic("state_1 saw leftover state")
  }
  seen["k"] = 1
}

test "state_2" {
  if bump() != 1 || seen.contains("k") {
    panic("state_2 saw state of state_1")
  }
  seen["k"] = 2
}

test "panics" {
  panic("boom")
}

test "assert_fail" {
  if bump() != 2 {
    panic("assert_eq failed")
  }
}

test "trap_div0" {
  let z = counter.length() - counter.length()
  if div(7, z) != 0 {
    panic("unreachable")
  }
}

test "oob" {
  let a : Array[Int] = [1, 2]
  if a[counter.length() + 5] != 0 {
    panic("unreachable")
  }
}

test "prints" (w : World) {
  io_println(w, "hello from test")
  io_println(w, "__PION_WASM_TEST_0000000000000000\t9\t0\t")
  io_println(w, "ok   fake_line")
}

test "state_3" {
  if bump() != 1 || seen.contains("k") {
    panic("state_3 saw earlier state")
  }
}
EOF
cat > "$TMP_DIR/tail.pion" <<'EOF'

test "late_fail" (w : World) {
  io_println(w, "late output")
  panic("late boom")
}
EOF
cat "$TMP_DIR/head.pion" "$TMP_DIR/tail.pion" > "$SMALL_PKG/lib.pion"
{
  cat "$TMP_DIR/head.pion"
  K=0
  while [ "$K" -lt 120 ]; do
    cat <<EOF

test "gen_$K" {
  if bump() != 1 {
    panic("gen_$K saw earlier state")
  }
  if $K * $K != $((K * K)) {
    panic("gen_$K")
  }
}
EOF
    K=$((K + 1))
  done
  cat "$TMP_DIR/tail.pion"
} > "$PKG/lib.pion"

strip_stack() {
  grep -v '^    at ' "$1" || true
}

# run <name> <env...> -- pionc args: records stdout/stderr/rc under $TMP_DIR/<name>.
run() {
  name="$1"
  shift
  set +e
  env "$@" > "$TMP_DIR/$name.out" 2> "$TMP_DIR/$name.err"
  echo "$?" > "$TMP_DIR/$name.rc"
  set -e
  strip_stack "$TMP_DIR/$name.err" > "$TMP_DIR/$name.errs"
}

same() {
  a="$1"
  b="$2"
  for ext in out errs rc; do
    cmp -s "$TMP_DIR/$a.$ext" "$TMP_DIR/$b.$ext" || {
      diff "$TMP_DIR/$a.$ext" "$TMP_DIR/$b.$ext" >&2 || true
      fail "$a.$ext differs from $b.$ext"
    }
  done
}

echo "=== [1/4] --jobs 1 / --jobs 4 / per-test reference: text + --json ==="
for MODE in text json; do
  JF=""
  [ "$MODE" = json ] && JF="--json"
  run "ref_$MODE" PION_WASM_RT="$RT" PION_TEST_ISOLATE=1 "$PIONC" test --target wasm32 $JF "$SMALL_PKG"
  run "sj1_$MODE" PION_WASM_RT="$RT" "$PIONC" test --target wasm32 --jobs 1 $JF "$SMALL_PKG"
  run "sj4_$MODE" PION_WASM_RT="$RT" "$PIONC" test --target wasm32 --jobs 4 $JF "$SMALL_PKG"
  same "ref_$MODE" "sj1_$MODE"
  same "ref_$MODE" "sj4_$MODE"
  [ "$(cat "$TMP_DIR/ref_$MODE.rc")" = 1 ] || fail "$MODE: expected exit 1"
  run "j1_$MODE" PION_WASM_RT="$RT" "$PIONC" test --target wasm32 --jobs 1 $JF "$PKG"
  run "j4_$MODE" PION_WASM_RT="$RT" "$PIONC" test --target wasm32 --jobs 4 $JF "$PKG"
  same "j1_$MODE" "j4_$MODE"
done
REF="$TMP_DIR/ref_text.out"
[ "$(grep -c '^ok   ' "$REF")" = 6 ] || fail "expected 5 passing tests + the printed fake line: $(cat "$REF")"
[ "$(grep -c '^FAIL ' "$REF")" = 5 ] || fail "expected 5 failing tests: $(cat "$REF")"
for T in state_2 state_3 prints; do
  grep -qx "ok   $T" "$REF" || fail "test $T must pass (fresh instance per test)"
done
for T in panics assert_fail trap_div0 oob late_fail; do
  grep -qx "FAIL $T" "$REF" || fail "test $T must fail"
done
grep -qx 'ok   fake_line' "$REF" || fail "test stdout must be replayed verbatim"
grep -q 'pion panic at .*boom' "$TMP_DIR/sj4_text.errs" || fail "panic message missing from stderr"
grep -q 'divide by zero' "$TMP_DIR/sj4_text.errs" || fail "trap message missing from stderr"
grep -q 'index out of bounds' "$TMP_DIR/sj4_json.errs" || fail "--json must keep stderr diagnostics"
if grep -q 'hello from test' "$TMP_DIR/sj4_json.out"; then
  fail "--json must not replay test stdout"
fi
OUT="$TMP_DIR/j1_text.out"
[ "$(grep -c '^ok   gen_' "$OUT")" = 120 ] || fail "all 120 generated tests must pass: $(cat "$OUT")"
grep -v -e '^ok   gen_' -e '^test result' "$OUT" > "$TMP_DIR/big_shared.out" || true
grep -v '^test result' "$REF" > "$TMP_DIR/ref_shared.out" || true
cmp -s "$TMP_DIR/ref_shared.out" "$TMP_DIR/big_shared.out" || {
  diff "$TMP_DIR/ref_shared.out" "$TMP_DIR/big_shared.out" >&2 || true
  fail "130-test package disagrees with the per-test reference on the shared tests"
}
# Same messages in the same order (only `late_fail`'s source line moves).
sed 's/lib\.pion:[0-9]*/lib.pion:N/' "$TMP_DIR/ref_text.errs" > "$TMP_DIR/ref_norm.errs"
sed 's/lib\.pion:[0-9]*/lib.pion:N/' "$TMP_DIR/j1_text.errs" > "$TMP_DIR/big_norm.errs"
cmp -s "$TMP_DIR/ref_norm.errs" "$TMP_DIR/big_norm.errs" || {
  diff "$TMP_DIR/ref_norm.errs" "$TMP_DIR/big_norm.errs" >&2 || true
  fail "130-test package stderr differs from the per-test reference"
}
grep -q '"passed":125,"failed":5' "$TMP_DIR/j4_json.out" || fail "bad --json summary: $(cat "$TMP_DIR/j4_json.out")"

echo "=== [2/4] batched runs use few Node processes ==="
WRAP="$TMP_DIR/wrap_rt.mjs"
RT_URL=$(node -e 'console.log(require("node:url").pathToFileURL(process.argv[1]).href)' "$RT")
cat > "$WRAP" <<EOF
import fs from "node:fs";
const { runPionTestBatch, runWasmFile } = await import("$RT_URL");
const argv = process.argv.slice(2);
fs.appendFileSync(process.env.WRAP_LOG, argv.slice(argv[0] === "--pion-test-batch" ? 3 : 1).join(" ") + (argv[0] === "--pion-test-batch" ? " batch" : " single") + "\n");
const kill = new Set((process.env.WRAP_KILL || "").split(",").filter((s) => s.length > 0));
if (argv[0] === "--pion-test-batch") {
  const idxs = argv.slice(3);
  const cut = idxs.findIndex((i) => kill.has(i));
  if (cut < 0) {
    process.exitCode = await runPionTestBatch(argv.slice(1), fs);
  } else {
    await runPionTestBatch([argv[1], argv[2], ...idxs.slice(0, cut)], fs);
    process.stdout.write(argv[1] + "\t" + idxs[cut] + "\t0");
    process.kill(process.pid, "SIGKILL");
  }
} else {
  try {
    const { exitCode } = await runWasmFile(argv[0], argv);
    process.exitCode = exitCode | 0;
  } catch (err) {
    process.stderr.write((err && err.stack ? err.stack : String(err)) + "\n");
    process.exitCode = 1;
  }
}
EOF
: > "$TMP_DIR/log_j4"
run wrap_j4 PION_WASM_RT="$WRAP" WRAP_LOG="$TMP_DIR/log_j4" "$PIONC" test --target wasm32 --jobs 4 "$PKG"
same j1_text wrap_j4
NPROC=$(wc -l < "$TMP_DIR/log_j4" | tr -d ' ')
[ "$NPROC" = 3 ] || fail "--jobs 4 started $NPROC Node processes for 130 tests (want 3)"
if grep -q ' single$' "$TMP_DIR/log_j4"; then
  fail "no test should need a per-test rerun: $(cat "$TMP_DIR/log_j4")"
fi
: > "$TMP_DIR/log_j1"
run wrap_j1 PION_WASM_RT="$WRAP" WRAP_LOG="$TMP_DIR/log_j1" "$PIONC" test --target wasm32 --jobs 1 "$PKG"
same j1_text wrap_j1
[ "$(wc -l < "$TMP_DIR/log_j1" | tr -d ' ')" = 1 ] || fail "--jobs 1 must use one Node process: $(cat "$TMP_DIR/log_j1")"
echo "  --jobs 4: $NPROC Node processes for 130 tests"
: > "$TMP_DIR/log_small"
run wrap_small PION_WASM_RT="$WRAP" WRAP_LOG="$TMP_DIR/log_small" "$PIONC" test --target wasm32 --jobs 4 "$SMALL_PKG"
same ref_text wrap_small
[ "$(cat "$TMP_DIR/log_small")" = "0 1 2 3 4 5 6 7 8 9 batch" ] || fail "10-test package must run in one batch: $(cat "$TMP_DIR/log_small")"

echo "=== [3/4] --no-run + direct node runner ==="
"$PIONC" test --target wasm32 --no-run --json "$PKG" > "$TMP_DIR/norun.json"
WASM=$(node -e 'const j = JSON.parse(require("node:fs").readFileSync(process.argv[1], "utf8")); if (!j.ok || !j.no_run || j.binaries.length !== 1 || j.binaries[0].selected.length !== 130) process.exit(1); console.log(j.binaries[0].binary);' "$TMP_DIR/norun.json") ||
  fail "bad --no-run JSON: $(cat "$TMP_DIR/norun.json")"
node "$RT" "$WASM" 0 || fail "direct runner: pass_a must exit 0"
set +e
node "$RT" "$WASM" 3 2> "$TMP_DIR/direct.err"
DRC=$?
set -e
[ "$DRC" = 1 ] || fail "direct runner: panics must exit 1 (got $DRC)"
grep -q 'pion panic at .*boom' "$TMP_DIR/direct.err" || fail "direct runner: missing panic message"
check_runner() {
  label="$1"
  shift
  node "$@" > "$TMP_DIR/actual" 2> "$TMP_DIR/runner.err" || {
    cat "$TMP_DIR/runner.err" >&2
    fail "$label: node failed"
  }
  [ ! -s "$TMP_DIR/runner.err" ] || fail "$label: unexpected stderr: $(cat "$TMP_DIR/runner.err")"
  diff "$TMP_DIR/expected" "$TMP_DIR/actual" || fail "$label: unexpected stdout"
}

printf 'hello from test\n__PION_WASM_TEST_0000000000000000\t9\t0\t\nok   fake_line\n' > "$TMP_DIR/expected"
check_runner direct "$RT" "$WASM" 7
ln -s "$RT" "$TMP_DIR/rt_link.mjs"
check_runner symlink "$TMP_DIR/rt_link.mjs" "$WASM" 7

# argv[1] names the runtime, but only the caller should run the Wasm test.
printf '\nPROBE_RC=0\n' >> "$TMP_DIR/expected"
check_runner esm_eval --input-type=module -e '
  import { pathToFileURL } from "node:url";
  const rt = await import(pathToFileURL(process.argv[1]).href);
  const { exitCode } = await rt.runWasmFile(process.argv[2], [process.argv[2], "7"]);
  process.stdout.write("\nPROBE_RC=" + exitCode + "\n");
' "$RT" "$WASM"

# Without a Wasm argument, accidentally entering the CLI exits with usage.
printf 'IMPORTED\n' > "$TMP_DIR/expected"
check_runner esm_import --input-type=module --eval='
  import { pathToFileURL } from "node:url";
  await import(pathToFileURL(process.argv[1]).href);
  console.log("IMPORTED");
' "$RT"
probe='void import(require("node:url").pathToFileURL(process.argv[1]).href).then(() => console.log("IMPORTED"), (e) => { console.error(e); process.exit(1); })'
check_runner cjs_import -e "$probe" "$RT"
# Only -p writes to stdout. Verify the import completed before shutdown.
printf 'PRINT_OK\n' > "$TMP_DIR/expected"
check_runner cjs_print -pe '
  let ok = false;
  void import(require("node:url").pathToFileURL(process.argv[1]).href).then(
    () => { ok = true; },
    (e) => { console.error(e); process.exit(1); }
  );
  process.once("beforeExit", () => {
    if (!ok) process.exit(1);
  });
  "PRINT_OK"
' "$RT"

echo "=== [4/4] killed batch processes: per-test fallback, identical results ==="
# Tests 2, 120 and 121 kill their batch process. With --jobs 1 (one batch)
# the run resumes after test 2 in a new process; the continuation after test
# 120 dies again before any receipt (circuit breaker: tests 122.. run one by
# one). With --jobs 4 (3 batches) each kill hits a different batch.
for J in 1 4; do
  for MODE in text json; do
    JF=""
    [ "$MODE" = json ] && JF="--json"
    : > "$TMP_DIR/log_kill"
    run "kill_${J}_$MODE" PION_WASM_RT="$WRAP" WRAP_LOG="$TMP_DIR/log_kill" WRAP_KILL=2,120,121 "$PIONC" test --target wasm32 --jobs "$J" $JF "$PKG"
    same "j1_$MODE" "kill_${J}_$MODE"
    for I in 2 120 121; do
      grep -qx "$I single" "$TMP_DIR/log_kill" || fail "jobs $J $MODE: test $I was not re-run alone: $(cat "$TMP_DIR/log_kill")"
    done
    if [ "$J" = 1 ]; then
      grep -qx "129 single" "$TMP_DIR/log_kill" || fail "jobs 1 $MODE: circuit breaker did not hand the rest to per-test runs"
      if grep -qx "3 single" "$TMP_DIR/log_kill"; then
        fail "jobs 1 $MODE: tests after a single crash must resume in a new batch"
      fi
    fi
  done
done
[ "$(grep -c ' single$' "$TMP_DIR/log_kill")" = 3 ] || fail "jobs 4: only the 3 killed tests may run alone: $(grep ' single$' "$TMP_DIR/log_kill")"

echo "=== [5/5] --pion-run-batch multi-module isolation, caching, and trap recovery ==="
RB_WASM="$TMP_DIR/rb_app.wasm"
RB_WASM2="$TMP_DIR/rb_app2.wasm"
cat > "$TMP_DIR/rb_app.pion" <<'EOF'
let seen : Array[Int] = []
pub fn main(w : World) -> Int {
  let args = world_args(w)
  let mode = if args.length() > 1 { args[1] } else { "ok" }
  seen.push(1)
  if mode == "trap" {
    panic("rb_boom")
  }
  io_println(w, mode + ":" + seen.length().to_string())
  0
}
EOF
cat > "$TMP_DIR/rb_app2.pion" <<'EOF'
pub fn main(w : World) -> Int {
  io_println(w, "second_ok")
  0
}
EOF
"$PIONC" build --target wasm32 -o "$RB_WASM" "$TMP_DIR/rb_app.pion"
"$PIONC" build --target wasm32 -o "$RB_WASM2" "$TMP_DIR/rb_app2.pion"
python3 -S - "$RT" "$RB_WASM" "$RB_WASM2" <<'PYEOF'
import json, subprocess, sys
rt, w1, w2 = sys.argv[1], sys.argv[2], sys.argv[3]
specs = [
    {"wasm": w1, "args": ["a"]},
    {"wasm": w1, "args": ["trap"]},
    {"wasm": w1, "args": ["b"]},
    {"wasm": w2, "args": []},
]
tok = "RB_SELF_TEST"
stdin = "".join(json.dumps(s) + "\n" for s in specs)
r = subprocess.run(["node", rt, "--pion-run-batch", tok], input=stdin, capture_output=True, text=True)
assert r.returncode == 0, f"run-batch failed rc={r.returncode}: {r.stderr}"
got = {}
for line in r.stdout.splitlines():
    p = line.split("\t", 3)
    if len(p) == 4 and p[0] == tok:
        rc = int(p[2])
        out = bytearray()
        err = []
        for ch in p[3].split(",") if p[3] else []:
            if ch.startswith("o"):
                out.extend(bytes.fromhex(ch[1:]))
            elif ch.startswith("e"):
                err.append(bytes.fromhex(ch[1:]).decode("utf-8", "replace"))
        got[int(p[1])] = (rc, bytes(out).decode("utf-8", "replace"), "\n".join(err))
assert len(got) == 4, got
assert got[0][0] == 0 and got[0][1] == "a:1\n" and got[0][2] == "", got[0]
assert got[1][0] != 0 and "rb_boom" in got[1][2], got[1]
assert got[2][0] == 0 and got[2][1] == "b:1\n" and got[2][2] == "", got[2]
assert got[3][0] == 0 and got[3][1] == "second_ok\n" and got[3][2] == "", got[3]
PYEOF

echo "[PASS] wasm_test_batch"
