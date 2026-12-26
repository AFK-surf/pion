#!/bin/sh
set -eu

# E2E tests for in-process allocation/RC budget counters:
# - `pionc test --profile[=alloc,rc|alloc|rc|all]` links libpionrt_prof.a with
#   in-process PION_PROF_MODES and no PION_PROF_OUT (no profile file written).
# - `std/os` `budget_counters` / `check_budget` report exact deltas, pass pure
#   scalar loops at max=0, fail allocating/RC-incrementing loops with counts,
#   report missing modes cleanly, and return unavailable Err in plain `test`.
# - Test CAS cache isolates plain, --profile=alloc,rc, --profile=alloc, and
#   --profile=rc runs on a shared PION_CACHE_DIR.
# - Unsupported modes (`cpu`, `counters`) and `--target wasm32 --profile` fail.
PIONC="${1:-}"
if [ -z "$PIONC" ] || [ ! -x "$PIONC" ]; then
  echo "usage: $0 <path-to-pionc>" >&2
  exit 1
fi

ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

CACHE_DIR="$TMP_DIR/cas"
mkdir -p "$CACHE_DIR" "$TMP_DIR/pkg"

cat > "$TMP_DIR/pkg/pion.toml" <<EOF
[package]
name = "budget_e2e"
version = "0.1.0"

[dependencies]
os = { path = "$ROOT_DIR/std/os" }
EOF

cat > "$TMP_DIR/pkg/lib.pion" <<'EOF'
struct Box {
  v : Int
}

fn scalar_loop(n : Int) -> Int {
  let mut acc = 0
  let mut i = 0
  while i < n {
    acc = acc + i * 3 + 1
    i = i + 1
  }
  acc
}

fn bump_rc(b : Box) -> Int {
  let arr : Array[Box] = [b, b, b]
  arr.length()
}

pub fn run_scalar(n : Int) -> Int {
  scalar_loop(n)
}

pub fn run_alloc_and_rc() -> Int {
  let b = Box::{ v: 42 }
  bump_rc(b)
}
EOF

cat > "$TMP_DIR/pkg/budget_test.pion" <<'EOF'
import "os"

fn str_has(s : String, sub : String) -> Bool {
  let sl = s.length()
  let nl = sub.length()
  if nl == 0 {
    return true
  }
  let mut i = 0
  while i + nl <= sl {
    let mut ok = true
    let mut j = 0
    while j < nl {
      if s.code_unit_at(i + j) != sub.code_unit_at(j) {
        ok = false
        break
      }
      j = j + 1
    }
    if ok {
      return true
    }
    i = i + 1
  }
  false
}

test "budget_plain_unavailable" (w : World) {
  let c = os::budget_counters(w)
  debug_assert(!c.available, "plain test must report available=false")
  match os::check_budget(w, max_heap_allocs=0L, max_rc_inc=0L, fn() -> Unit { () }) {
    Ok(_) => panic("plain test must return Err")
    Err(msg) => debug_assert(
      msg == "budget counters unavailable; run with pionc test --profile=alloc,rc",
      "unexpected plain msg: " + msg,
    )
  }
}

test "budget_alloc_and_rc" (w : World) {
  let c = os::budget_counters(w)
  debug_assert(c.available, "profile test must report available=true")
  let mut sink = 0
  match os::check_budget(w, max_heap_allocs=0L, max_rc_inc=0L, fn() -> Unit {
    sink = run_scalar(200)
  }) {
    Ok(d) => debug_assert(
      d.available && d.heap_allocs == 0L && d.backing_allocs == 0L && d.rc_inc == 0L && sink > 0,
      "unexpected scalar delta",
    )
    Err(msg) => panic("scalar hot loop exceeded zero budget: " + msg)
  }
  let mut sink2 = 0
  match os::check_budget(w, max_heap_allocs=0L, max_rc_inc=0L, fn() -> Unit {
    sink2 = run_alloc_and_rc()
  }) {
    Ok(_) => panic("allocating closure unexpectedly passed zero budget")
    Err(msg) => debug_assert(
      sink2 == 3 && str_has(msg, "heap_allocs=") && str_has(msg, "rc_inc="),
      "unexpected alloc+rc err: " + msg,
    )
  }
}

test "budget_alloc_only" (w : World) {
  let c = os::budget_counters(w)
  debug_assert(c.available, "alloc-only profile test must report available=true")
  match os::check_budget(w, max_heap_allocs=0L, fn() -> Unit {
    let _ = run_scalar(100)
  }) {
    Ok(d) => debug_assert(d.heap_allocs == 0L, "expected 0 heap allocs")
    Err(msg) => panic("alloc-only scalar failed: " + msg)
  }
  match os::check_budget(w, max_rc_inc=0L, fn() -> Unit { () }) {
    Ok(_) => panic("alloc-only must reject max_rc_inc")
    Err(msg) => debug_assert(str_has(msg, "missing rc mode"), "unexpected msg: " + msg)
  }
}

test "budget_rc_only" (w : World) {
  let c = os::budget_counters(w)
  debug_assert(c.available, "rc-only profile test must report available=true")
  match os::check_budget(w, max_rc_inc=0L, fn() -> Unit {
    let _ = run_scalar(100)
  }) {
    Ok(d) => debug_assert(d.rc_inc == 0L, "expected 0 rc_inc")
    Err(msg) => panic("rc-only scalar failed: " + msg)
  }
  match os::check_budget(w, max_heap_allocs=0L, fn() -> Unit { () }) {
    Ok(_) => panic("rc-only must reject max_heap_allocs")
    Err(msg) => debug_assert(str_has(msg, "missing alloc mode"), "unexpected msg: " + msg)
  }
}
EOF

# 1. Plain test run (populates plain CAS entry).
PION_CACHE_DIR="$CACHE_DIR" "$PIONC" test --filter budget_plain_unavailable "$TMP_DIR/pkg" >/dev/null ||
  fail "plain test failed"

# 2. Bare --profile (defaults to alloc,rc), dev and --release.
PION_CACHE_DIR="$CACHE_DIR" "$PIONC" test --profile --filter budget_alloc_and_rc "$TMP_DIR/pkg" >/dev/null ||
  fail "bare --profile (dev) failed"
PION_CACHE_DIR="$CACHE_DIR" "$PIONC" test --release --profile=alloc,rc --filter budget_alloc_and_rc "$TMP_DIR/pkg" >/dev/null ||
  fail "--release --profile=alloc,rc failed"

# 3. Single-mode profiles on the same shared CAS.
PION_CACHE_DIR="$CACHE_DIR" "$PIONC" test --profile=alloc --filter budget_alloc_only "$TMP_DIR/pkg" >/dev/null ||
  fail "--profile=alloc failed"
PION_CACHE_DIR="$CACHE_DIR" "$PIONC" test --profile=rc --filter budget_rc_only "$TMP_DIR/pkg" >/dev/null ||
  fail "--profile=rc failed"

# 4. Re-running plain test must not be poisoned by prior --profile runs.
PION_CACHE_DIR="$CACHE_DIR" "$PIONC" test --filter budget_plain_unavailable "$TMP_DIR/pkg" >/dev/null ||
  fail "plain test after profile runs was poisoned"

# 5. Unsupported modes and wasm32 are rejected cleanly.
if PION_CACHE_DIR="$CACHE_DIR" "$PIONC" test --profile=cpu --filter budget_plain_unavailable "$TMP_DIR/pkg" >/dev/null 2>&1; then
  fail "--profile=cpu should be rejected by pionc test"
fi
if PION_CACHE_DIR="$CACHE_DIR" "$PIONC" test --profile=counters --filter budget_plain_unavailable "$TMP_DIR/pkg" >/dev/null 2>&1; then
  fail "--profile=counters should be rejected by pionc test"
fi
if PION_CACHE_DIR="$CACHE_DIR" "$PIONC" test --target wasm32 --profile=alloc,rc --filter budget_plain_unavailable "$TMP_DIR/pkg" >/dev/null 2>&1; then
  fail "--target wasm32 --profile=alloc,rc should be rejected by pionc test"
fi

# 6. No stray profile output file written into package directory.
BAD_FILES=$(find "$TMP_DIR/pkg" -name '*.raw' -o -name '*.json' -o -name '*.prof')
if [ -n "$BAD_FILES" ]; then
  fail "unexpected profile output files in package dir: $BAD_FILES"
fi

echo "[PASS] budget_counters E2E: plain, --profile (dev/release/alloc/rc), CAS isolation, rejections, zero file output"
