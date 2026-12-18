#!/bin/sh
# End-to-end soundness of the `testres/` pure-test result cache (SPEC.md §5.3):
#   1. Cold run of an all-pure package, then a warm run: every test HITs
#      `testres/`, the package links nothing and starts no process.
#   2. A broken tested function MISSes its tests, which FAIL (never a stale pass).
#   3. Editing one function MISSes only the tests that reach it.
#   4. `World`, `clock_monotonic_us`, mutable top-level global, `extern "C"`
#      and failing tests are never cached (`impure=` / no entry).
#   5. `--no-test-cache` and `PION_NO_TEST_CACHE=1` run everything and write
#      nothing; `--no-run` and `--events` never consult `testres/`.
#   6. Multi-round differential: after every single edit, a warm run with
#      `testres/` prints the same `--json` and text as `--no-test-cache`.
#   7. `pionc cache` governance: `testres:` rows are indexed, `pack-ci` keeps
#      them unless `--drop-testres`, `clear` removes them.
#
# Usage: sh tests/e2e/testres_cache/run_e2e.sh <pionc>
set -eu
. "$(dirname -- "$0")/../lib.sh"

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  *) PIONC="$(CDPATH= cd -- "$(dirname -- "$PIONC")" && pwd)/$(basename -- "$PIONC")" ;;
esac

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
CAS="$TMP_DIR/cas"
mkdir -p "$CAS"
export PION_CACHE_DIR="$CAS"

fail() {
  echo "FAIL (testres_cache): $*" >&2
  exit 1
}

# run_trace <out> <args...>: `pionc test` with CAS tracing, stdout+stderr to <out>.
run_trace() {
  _out="$1"
  shift
  PION_CAS_TRACE=1 "$PIONC" test "$@" > "$_out" 2>&1 || return $?
}

expect_line() {
  grep -F -- "$2" "$1" > /dev/null || { cat "$1" >&2; fail "$3: missing \`$2\`"; }
}

reject_line() {
  if grep -E -- "$2" "$1" > /dev/null; then
    cat "$1" >&2
    fail "$3: unexpected \`$2\`"
  fi
}

n_entries() {
  find "$CAS/testres" -type f 2> /dev/null | grep -E '/[0-9a-f]{64}$' | wc -l | tr -d ' '
}

WS="$TMP_DIR/ws"
mkdir -p "$WS/core" "$WS/app" "$WS/mixed"
wf > "$WS/pion.toml" <<'EOF'
[workspace]
members = ["core", "app", "mixed"]
EOF
wf > "$WS/core/pion.toml" <<'EOF'
[package]
name = "core"
version = "0.1.0"
EOF
wf > "$WS/core/lib.pion" <<'EOF'
pub fn fib(n : Int) -> Int {
  if n < 2 { n } else { fib(n - 1) + fib(n - 2) }
}

pub fn triple(x : Int) -> Int {
  x * 3
}

test "core_fib" {
  if fib(20) != 6765 { panic("fib") }
}

test "core_triple" {
  if triple(2) != 6 { panic("triple") }
}
EOF
wf > "$WS/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
core = { path = "../core" }
EOF
wf > "$WS/app/lib.pion" <<'EOF'
import "core"

let TABLE : Array[Int] = [1, 2, 3]

test "app_fib" {
  if core::fib(10) != 55 { panic("app_fib") }
}

test "app_triple" {
  if core::triple(5) != 15 { panic("app_triple") }
}

test "app_table" {
  if TABLE[2] != 3 { panic("table") }
}
EOF
wf > "$WS/mixed/pion.toml" <<'EOF'
[package]
name = "mixed"
version = "0.1.0"
EOF
wf > "$WS/mixed/lib.pion" <<'EOF'
let LOG : Array[Int] = []

extern "C" fn c_abs(x : Int) -> Int = "abs"

fn log_it(x : Int) -> Int {
  LOG.push(x)
  LOG.length()
}

pub fn sq(x : Int) -> Int {
  x * x
}

test "m_pure" {
  if sq(4) != 16 { panic("sq") }
}

test "m_clock" {
  if clock_monotonic_us() < 0L { panic("clock") }
}

test "m_world" (w : World) {
  io_println(w, "hello from world test")
}

test "m_mut_global" {
  if log_it(7) < 1 { panic("log") }
}

test "m_extern" {
  if c_abs(-3) != 3 { panic("abs") }
}
EOF

echo "=== [1/7] cold -> warm: 100% testres HIT, zero links and starts ==="
run_trace "$TMP_DIR/c1.txt" "$WS/core" || { cat "$TMP_DIR/c1.txt" >&2; fail "cold run"; }
expect_line "$TMP_DIR/c1.txt" "[cas] testres=core hit=0 miss=2 impure=0" "cold"
[ "$(n_entries)" = "2" ] || fail "cold run wrote $(n_entries) testres entries, want 2"
run_trace "$TMP_DIR/c2.txt" "$WS/core" || { cat "$TMP_DIR/c2.txt" >&2; fail "warm run"; }
expect_line "$TMP_DIR/c2.txt" "[cas] testres=core hit=2 miss=0 impure=0" "warm"
reject_line "$TMP_DIR/c2.txt" '^\[test\] (bins built|run=)' "warm all-hit run linked or started a test binary"
expect_line "$TMP_DIR/c2.txt" "test core::core_fib ... ok" "warm text"
expect_line "$TMP_DIR/c2.txt" "test result: ok. 2 passed; 0 failed" "warm summary"
grep -E '^testres:[0-9a-f]{64}	8	' "$CAS/index.tsv" > /dev/null || fail "testres: rows missing from index.tsv"

echo "=== [2/7] broken tested function: MISS and FAIL, never a stale pass ==="
cp "$WS/core/lib.pion" "$TMP_DIR/core_lib.orig"
sed 's/fib(n - 1) + fib(n - 2)/fib(n - 1) + fib(n - 2) + 1/' "$TMP_DIR/core_lib.orig" > "$WS/core/lib.pion"
if run_trace "$TMP_DIR/b1.txt" "$WS/core"; then
  cat "$TMP_DIR/b1.txt" >&2
  fail "broken fib must fail"
fi
expect_line "$TMP_DIR/b1.txt" "[cas] testres=core hit=1 miss=1 impure=0" "broken fib"
expect_line "$TMP_DIR/b1.txt" "test core::core_fib ... FAILED" "broken fib verdict"
expect_line "$TMP_DIR/b1.txt" "test core::core_triple ... ok" "untouched test"
before="$(n_entries)"
if run_trace "$TMP_DIR/b2.txt" "$WS/core"; then fail "broken fib must keep failing"; fi
expect_line "$TMP_DIR/b2.txt" "[cas] testres=core hit=1 miss=1 impure=0" "a failure is never cached"
[ "$(n_entries)" = "$before" ] || fail "a failing test wrote a testres entry"
cp "$TMP_DIR/core_lib.orig" "$WS/core/lib.pion"
run_trace "$TMP_DIR/b3.txt" "$WS/core" || fail "restored fib"
expect_line "$TMP_DIR/b3.txt" "[cas] testres=core hit=2 miss=0 impure=0" "restored source hits the old pass"
# A torn or foreign entry is a miss, rerun and rewritten; a symlink is never followed.
for f in "$CAS"/testres/*; do printf 'pass-v' > "$f"; break; done
run_trace "$TMP_DIR/b4.txt" "$WS/core" || fail "torn entry"
expect_line "$TMP_DIR/b4.txt" "[cas] testres=core hit=1 miss=1 impure=0" "a torn entry is a miss"
run_trace "$TMP_DIR/b5.txt" "$WS/core" || fail "rewritten entry"
expect_line "$TMP_DIR/b5.txt" "[cas] testres=core hit=2 miss=0 impure=0" "the torn entry was rewritten"
for f in "$CAS"/testres/*; do
  printf 'pass-v1\n' > "$TMP_DIR/outside"
  rm -f "$f"
  ln -s "$TMP_DIR/outside" "$f"
  break
done
run_trace "$TMP_DIR/b6.txt" "$WS/core" || fail "symlinked entry"
expect_line "$TMP_DIR/b6.txt" "[cas] testres=core hit=1 miss=1 impure=0" "a symlinked entry is a miss"
[ "$(cat "$TMP_DIR/outside")" = "pass-v1" ] || fail "the symlink target was written"
[ -L "$(ls -d "$CAS"/testres/* | head -1)" ] && fail "the symlinked entry was not replaced"

echo "=== [3/7] one edited function MISSes only the tests reaching it ==="
run_trace "$TMP_DIR/u0.txt" "$WS/app" || { cat "$TMP_DIR/u0.txt" >&2; fail "app cold"; }
expect_line "$TMP_DIR/u0.txt" "[cas] testres=app hit=0 miss=3 impure=0" "app cold"
sed 's/x \* 3/x + x + x/' "$TMP_DIR/core_lib.orig" > "$WS/core/lib.pion"
run_trace "$TMP_DIR/u1.txt" "$WS/app" || { cat "$TMP_DIR/u1.txt" >&2; fail "app after triple edit"; }
expect_line "$TMP_DIR/u1.txt" "[cas] testres=app hit=2 miss=1 impure=0" "dependency edit"
expect_line "$TMP_DIR/u1.txt" "test app::app_triple ... ok" "app_triple reran"
cp "$TMP_DIR/core_lib.orig" "$WS/core/lib.pion"
# Reachability selection composes: a selected test still hits when unchanged.
"$PIONC" test --write-reach "$TMP_DIR/base.json" "$WS/app" > /dev/null 2>&1 || fail "--write-reach"
sed 's/x \* 3/x + x + x/' "$TMP_DIR/core_lib.orig" > "$WS/core/lib.pion"
run_trace "$TMP_DIR/u2.txt" --affected-from "$TMP_DIR/base.json" "$WS/app" || { cat "$TMP_DIR/u2.txt" >&2; fail "--affected-from"; }
expect_line "$TMP_DIR/u2.txt" "[cas] testres=app hit=1 miss=0 impure=0" "--affected-from selected only app_triple, already cached"
expect_line "$TMP_DIR/u2.txt" "test result: ok. 1 passed; 0 failed" "--affected-from summary"
cp "$TMP_DIR/core_lib.orig" "$WS/core/lib.pion"

echo "=== [4/7] World, clock, mutable global, extern \"C\" and failing tests are never cached ==="
run_trace "$TMP_DIR/m1.txt" "$WS/mixed" || { cat "$TMP_DIR/m1.txt" >&2; fail "mixed cold"; }
expect_line "$TMP_DIR/m1.txt" "[cas] testres=mixed hit=0 miss=1 impure=4" "mixed cold"
run_trace "$TMP_DIR/m2.txt" "$WS/mixed" || { cat "$TMP_DIR/m2.txt" >&2; fail "mixed warm"; }
expect_line "$TMP_DIR/m2.txt" "[cas] testres=mixed hit=1 miss=0 impure=4" "mixed warm"
expect_line "$TMP_DIR/m2.txt" "[test] bins built=" "impure tests still link and run"
expect_line "$TMP_DIR/m2.txt" "hello from world test" "World test ran again"
for t in m_pure m_clock m_world m_mut_global m_extern; do
  expect_line "$TMP_DIR/m2.txt" "test mixed::$t ... ok" "mixed order"
done
# Text order is the source order, cached and run tests interleaved.
grep -E '^test mixed::' "$TMP_DIR/m2.txt" | sed 's/ \.\.\..*//' > "$TMP_DIR/m2.order"
printf 'test mixed::m_pure\ntest mixed::m_clock\ntest mixed::m_world\ntest mixed::m_mut_global\ntest mixed::m_extern\n' > "$TMP_DIR/want.order"
cmp -s "$TMP_DIR/m2.order" "$TMP_DIR/want.order" || fail "mixed result order changed"

echo "=== [5/7] --no-test-cache / PION_NO_TEST_CACHE=1 / --no-run / --events bypass testres ==="
before="$(n_entries)"
run_trace "$TMP_DIR/n1.txt" --no-test-cache "$WS/core" || fail "--no-test-cache run"
reject_line "$TMP_DIR/n1.txt" 'testres=' "--no-test-cache consulted testres"
expect_line "$TMP_DIR/n1.txt" "[test] bins built=" "--no-test-cache must run the binary"
# A subshell: an assignment before a function call outlives it in POSIX sh.
(
  PION_NO_TEST_CACHE=1
  export PION_NO_TEST_CACHE
  run_trace "$TMP_DIR/n2.txt" "$WS/core"
) || fail "PION_NO_TEST_CACHE run"
reject_line "$TMP_DIR/n2.txt" 'testres=' "PION_NO_TEST_CACHE=1 consulted testres"
run_trace "$TMP_DIR/n3.txt" --no-run "$WS/core" || fail "--no-run"
reject_line "$TMP_DIR/n3.txt" 'testres=' "--no-run consulted testres"
run_trace "$TMP_DIR/n4.txt" --events "$TMP_DIR/ev.jsonl" "$WS/core" || fail "--events"
reject_line "$TMP_DIR/n4.txt" 'testres=' "--events consulted testres"
[ "$(n_entries)" = "$before" ] || fail "a bypassed run wrote testres entries"

echo "=== [6/7] multi-round differential: testres vs --no-test-cache ==="
cp "$WS/app/lib.pion" "$TMP_DIR/app_lib.orig"
round=0
for edit in \
  's/x \* 3/x * 4/' \
  's/x \* 3/x * 3 + 0/' \
  's/if n < 2 { n }/if n < 2 { n + 0 }/' \
  's/if n < 2 { n }/if n < 1 { n }/'; do
  round=$((round + 1))
  sed "$edit" "$TMP_DIR/core_lib.orig" > "$WS/core/lib.pion"
  for mode in text json; do
    flag=""
    [ "$mode" = json ] && flag="--json"
    # Warm the cache for this source state, then compare a cached run with a full run.
    "$PIONC" test $flag "$WS" > /dev/null 2>&1 || true
    rc_a=0
    PION_CAS_TRACE=1 "$PIONC" test $flag "$WS" > "$TMP_DIR/r$round.$mode.a" 2> "$TMP_DIR/r$round.$mode.trace" || rc_a=$?
    grep -E '^\[cas\] testres=core hit=[1-9]' "$TMP_DIR/r$round.$mode.trace" > /dev/null ||
      fail "round $round ($mode): the warm run served nothing from testres"
    rc_b=0
    "$PIONC" test $flag --no-test-cache "$WS" > "$TMP_DIR/r$round.$mode.b" 2> /dev/null || rc_b=$?
    [ "$rc_a" = "$rc_b" ] || fail "round $round ($mode): exit $rc_a with testres vs $rc_b without"
    cmp -s "$TMP_DIR/r$round.$mode.a" "$TMP_DIR/r$round.$mode.b" || {
      diff "$TMP_DIR/r$round.$mode.a" "$TMP_DIR/r$round.$mode.b" >&2 || true
      fail "round $round ($mode): output differs between testres and --no-test-cache"
    }
  done
done
cp "$TMP_DIR/core_lib.orig" "$WS/core/lib.pion"

echo "=== [7/7] cache governance: pack-ci keeps testres unless --drop-testres, clear removes it ==="
"$PIONC" test "$WS/core" > /dev/null 2>&1 || fail "rewarm core"
[ "$(n_entries)" -ge 2 ] || fail "testres entries missing before pack-ci"
"$PIONC" cache pack-ci --cache-dir "$CAS" > /dev/null 2>&1 || fail "pack-ci"
[ "$(n_entries)" -ge 2 ] || fail "pack-ci dropped testres entries by default"
run_trace "$TMP_DIR/p1.txt" "$WS/core" || fail "after pack-ci"
expect_line "$TMP_DIR/p1.txt" "[cas] testres=core hit=2 miss=0 impure=0" "testres survives pack-ci"
"$PIONC" cache pack-ci --cache-dir "$CAS" --drop-testres > /dev/null 2>&1 || fail "pack-ci --drop-testres"
[ "$(n_entries)" = "0" ] || fail "--drop-testres kept $(n_entries) entries"
run_trace "$TMP_DIR/p2.txt" "$WS/core" || fail "after --drop-testres"
expect_line "$TMP_DIR/p2.txt" "[cas] testres=core hit=0 miss=2 impure=0" "re-run after --drop-testres"
mkdir -p "$CAS/testres"
printf 'junk\n' > "$CAS/testres/not-a-key"
"$PIONC" cache clear > /dev/null 2>&1 || fail "cache clear"
[ -z "$(find "$CAS/testres" -type f 2> /dev/null)" ] || fail "cache clear left testres files"

echo "testres_cache: all checks passed"
