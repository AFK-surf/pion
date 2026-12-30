#!/bin/sh
# End-to-end soundness of the `testres/` pure-test result cache (SPEC.md §5.3):
#   1. Cold run of an all-pure package, then a warm run: every test HITs
#      `testres/`, the package links nothing and starts no process.
#   2. A broken tested function MISSes its tests, which FAIL (never a stale pass).
#   3. Editing one function MISSes only the tests that reach it.
#   4. `World`, `clock_monotonic_us`, mutable top-level global, `extern "C"`
#      and failing tests are never cached (`impure=` / no entry).
#   5. `--no-test-cache`, `PION_NO_TEST_CACHE=1` and `--no-run` bypass
#      `testres/` and write nothing; `--events` reads, writes and replays
#      `testres/` hits with matching NDJSON events (all-hit, `--isolate`,
#      mixed report order, cold-to-warm, partial failure, and bypass).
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

BASE_TMP="$(mktemp -d)"
trap 'rm -rf "$BASE_TMP"' EXIT
TMP_DIR="$BASE_TMP"
CAS="$TMP_DIR/cas"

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
  _rg_cpus=$(usable_cpus)
  _rg_rc=0
  if [ "$_rg_cpus" -lt 2 ]; then
    for _rg_fn in "$@"; do
      (
        TMP_DIR="$BASE_TMP/g_$_rg_fn"
        CAS="$TMP_DIR/cas"
        mkdir -p "$CAS"
        export PION_CACHE_DIR="$CAS"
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
    _rg_dir="$BASE_TMP/g_$_rg_fn"
    _rg_log="$BASE_TMP/g_$_rg_fn.log"
    mkdir -p "$_rg_dir/cas"
    (
      TMP_DIR="$_rg_dir"
      CAS="$_rg_dir/cas"
      export PION_CACHE_DIR="$CAS"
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
    cat "$BASE_TMP/g_$_rg_fn.log"
  done
  return "$_rg_rc"
}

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

no_sidecars() {
  [ -z "$(find "$PION_CACHE_DIR" -name '*.reach' -print)" ] || fail "unexpected reach sidecars: $1"
}

check_reach_written() {
  _j="$1"
  _label="$2"
  python3 -SI - "$_j" "$_label" <<'PY'
import json, sys
doc = json.load(open(sys.argv[1]))
assert doc.get("ok") is True and doc.get("reach_snapshot") == {"written": True}, (sys.argv[2], doc)
PY
}

# Zero-sleep FIFO handshake helpers with strict wall-clock deadlines.
rp_wait_fifo() {
  python3 -SI - "$1" "$2" <<'PY'
import errno, os, select, sys, time
fifo, pid = sys.argv[1], int(sys.argv[2])
deadline = time.monotonic() + 30.0
fd = os.open(fifo, os.O_RDONLY | os.O_NONBLOCK)
try:
    buf = b""
    while time.monotonic() < deadline:
        rem = max(0.05, min(0.25, deadline - time.monotonic()))
        r, _, _ = select.select([fd], [], [], rem)
        if r:
            chunk = os.read(fd, 4096)
            if chunk:
                buf += chunk
                if b"\n" in buf:
                    sys.exit(0)
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            sys.stderr.write(f"process {pid} exited before signaling {fifo}\n")
            sys.exit(1)
    sys.stderr.write(f"timed out waiting on {fifo}\n")
    sys.exit(1)
finally:
    os.close(fd)
PY
}

rp_release_fifo() {
  python3 -SI - "$1" <<'PY'
import errno, os, select, sys, time
fifo = sys.argv[1]
deadline = time.monotonic() + 30.0
while time.monotonic() < deadline:
    try:
        fd = os.open(fifo, os.O_WRONLY | os.O_NONBLOCK)
    except OSError as e:
        if e.errno == errno.ENXIO:
            select.select([], [], [], 0.02)
            continue
        raise
    try:
        os.write(fd, b"go\n")
        sys.exit(0)
    finally:
        os.close(fd)
sys.stderr.write(f"timed out releasing {fifo}\n")
sys.exit(1)
PY
}

rp_age_index() {
  python3 -SI - "$1" "$2" <<'PY'
import sys
idx, match_sub = sys.argv[1], sys.argv[2]
lines = open(idx).read().splitlines()
out = []
changed = 0
for ln in lines:
    cols = ln.split("\t")
    if len(cols) >= 3 and match_sub in cols[0]:
        cols[2] = "1"
        changed += 1
        out.append("\t".join(cols))
    else:
        out.append(ln)
assert changed > 0, f"no index rows matched {match_sub!r}"
open(idx, "w").write("\n".join(out) + "\n")
PY
}

rp_assert_no_reach_tmp() {
  _tdir="$1"
  _lbl="$2"
  _left="$(find "$_tdir" -maxdepth 1 -name '*.reach.tmp.*' -print 2>/dev/null || true)"
  [ -z "$_left" ] || fail "$_lbl left temp files: $_left"
}

rp_lock_assert_blocked() {
  # Zero-sleep lock-linearization check: waits for pause after private tmp write,
  # acquires index.tsv.lock exclusively, releases pause, confirms pin flush lands
  # while target .reach stays unpublished until lock release (wrote_under_lock=False).
  python3 -SI - "$@" <<'PY'
import errno, fcntl, glob, os, re, select, sys, time
cas, ready_fifo, release_fifo, pid_s, pin_re_s, tdir, ext, label = sys.argv[1:9]
pid = int(pid_s)
pin_re = re.compile(pin_re_s)
deadline = time.monotonic() + 30.0

def wait_dt(dt):
    select.select([], [], [], max(0.005, dt))

def release():
    while time.monotonic() < deadline:
        try:
            fd = os.open(release_fifo, os.O_WRONLY | os.O_NONBLOCK)
        except OSError as e:
            if e.errno == errno.ENXIO:
                wait_dt(0.02)
                continue
            raise
        try:
            os.write(fd, b"go\n")
            return
        finally:
            os.close(fd)
    raise RuntimeError(f"{label}: timed out releasing {release_fifo}")

def alive():
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False

def targets():
    return sorted(glob.glob(os.path.join(tdir, "*" + ext)))

def pin_matched():
    for pf in glob.glob(os.path.join(cas, "pins", "*.pin")):
        try:
            txt = open(pf).read()
        except OSError:
            continue
        for ln in txt.splitlines():
            if pin_re.search(ln):
                return ln
    return ""

fd = os.open(ready_fifo, os.O_RDONLY | os.O_NONBLOCK)
try:
    buf = b""
    while time.monotonic() < deadline:
        r, _, _ = select.select([fd], [], [], 0.05)
        if r:
            chunk = os.read(fd, 4096)
            if chunk:
                buf += chunk
                if b"\n" in buf:
                    break
        if not alive():
            raise RuntimeError(f"{label}: pid {pid} exited before {ready_fifo}")
    else:
        raise RuntimeError(f"{label}: timed out waiting for {ready_fifo}")
finally:
    os.close(fd)

cur_t = targets()
if cur_t:
    release()
    raise RuntimeError(f"{label}: target .reach existed before publish: {cur_t}")
tmps = sorted(glob.glob(os.path.join(tdir, "*.reach.tmp.*")))
if not tmps:
    release()
    raise RuntimeError(f"{label}: expected private .reach.tmp.* before publish in {tdir}")

lock_fd = os.open(os.path.join(cas, "index.tsv.lock"), os.O_CREAT | os.O_RDWR, 0o644)
try:
    fcntl.flock(lock_fd, fcntl.LOCK_EX)
    release()
    matched = ""
    while time.monotonic() < deadline:
        cur_t = targets()
        if cur_t:
            raise RuntimeError(f"{label}: wrote_under_lock=True published {cur_t}")
        matched = pin_matched()
        if matched:
            break
        if not alive():
            raise RuntimeError(f"{label}: pid {pid} exited while index.tsv.lock held")
        wait_dt(0.02)
    if not matched:
        raise RuntimeError(f"{label}: pin matching {pin_re_s!r} not flushed before lock wait")
    hold_until = time.monotonic() + 0.30
    while time.monotonic() < hold_until:
        cur_t = targets()
        if cur_t:
            raise RuntimeError(f"{label}: wrote_under_lock=True after pin flush: {cur_t}")
        if not alive():
            raise RuntimeError(f"{label}: pid {pid} exited while index.tsv.lock held")
        wait_dt(0.02)
finally:
    fcntl.flock(lock_fd, fcntl.LOCK_UN)
    os.close(lock_fd)
PY
}

# Build read-only fixtures shared across parallel groups once before spawning.
SHARED_S="$BASE_TMP/shared_sliced_8k"
mkdir -p "$SHARED_S/ws/sdep" "$SHARED_S/ws/sapp"
printf '[workspace]\nmembers = ["sdep", "sapp"]\n' > "$SHARED_S/ws/pion.toml"
printf '[package]\nname = "sdep"\nversion = "0.1.0"\n' > "$SHARED_S/ws/sdep/pion.toml"
printf '[package]\nname = "sapp"\nversion = "0.1.0"\n[dependencies]\nsdep = { path = "../sdep" }\n' > "$SHARED_S/ws/sapp/pion.toml"
wf > "$SHARED_S/ws/sapp/main.pion" <<'EOF'
import "sdep"
pub fn main() -> Int { sdep::f0(1) + sdep::wrap_len("a") - 2 }
test "ok" {
  if sdep::f0(1) != 1 { panic("bad") }
  if sdep::wrap_len("a") != 1 { panic("bad-gen") }
}
EOF
python3 -SI - "$SHARED_S/ws/sdep" <<'PY'
from pathlib import Path
import sys
d = Path(sys.argv[1])
# 18 files (> PKG_GROUP_THRESHOLD=16, single group) x ~504 lines (~9,072 >= 8,000).
# Includes a non-exported RC helper (`weak function` closure / array literal)
# called inside a loop (catches slice=false inline_rc planning) and a generic
# helper called across files/units (catches dropped mono requests).
for i in range(18):
    if i == 0:
        lines = [
            "pub fn wrap[T](x : T) -> Array[T] { [x] }",
            "pub fn wrap_len(s : String) -> Int { wrap(s).length() }",
            "pub fn apply_s(s : String, f : (String) -> Int) -> Int { f(s) }",
            "fn rc_loop(s : String, n : Int) -> Int {",
            "  let mut acc = 0",
            "  let mut k = 0",
            "  let g = fn(x : String) -> Int { let xs = [x]; xs.length() }",
            "  while k < n {",
            "    let a = [(s, k)]",
            "    let b = [s, s + k.to_string()]",
            "    acc = acc + a.length() + b.length() - 2 + g(s) + apply_s(s, g) - 2",
            "    k = k + 1",
            "  }",
            "  acc",
            "}",
            "pub fn f0(x : Int) -> Int {",
            "  let mut acc = x",
        ]
    else:
        lines = [f"pub fn f{i}(x : Int) -> Int {{", "  let mut acc = x"]
    for j in range(500):
        lines.append(f"  acc = acc + {1 if j % 2 == 0 else -1}")
    if i == 0:
        lines.append("  acc = acc + rc_loop(\"hi\", 2) - 2 + wrap(acc).length() - 1")
    lines.extend(["  acc", "}"])
    (d / f"m{i:02d}.pion").write_text("\n".join(lines) + "\n")
PY

SHARED_P="$BASE_TMP/shared_reach_pin"
mkdir -p "$SHARED_P/ws/pa" "$SHARED_P/ws/pb" "$SHARED_P/peer"
wf > "$SHARED_P/ws/pion.toml" <<'EOF'
[workspace]
members = ["pa", "pb"]
EOF
wf > "$SHARED_P/ws/pa/pion.toml" <<'EOF'
[package]
name = "pa"
version = "0.1.0"
EOF
wf > "$SHARED_P/ws/pa/lib.pion" <<'EOF'
pub fn pa_val(x : Int) -> Int { x + 11 }
test "pa_ok" {
  if pa_val(3) != 14 { panic("pa") }
}
EOF
wf > "$SHARED_P/ws/pb/pion.toml" <<'EOF'
[package]
name = "pb"
version = "0.1.0"
EOF
wf > "$SHARED_P/ws/pb/lib.pion" <<'EOF'
pub fn pb_val(x : Int) -> Int { x + 22 }
test "pb_ok" {
  if pb_val(3) != 25 { panic("pb") }
}
EOF
wf > "$SHARED_P/peer/pion.toml" <<'EOF'
[package]
name = "peer"
version = "0.1.0"
EOF
wf > "$SHARED_P/peer/lib.pion" <<'EOF'
pub fn peer_val(x : Int) -> Int { x * 3 + 7 }
test "peer_ok" {
  if peer_val(5) != 22 { panic("peer") }
}
EOF

tr_group_1() {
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
  if (unsafe { c_abs(-3) }) != 3 { panic("abs") }
}
EOF

echo "=== [1/8] cold -> warm: 100% testres HIT, zero links and starts ==="
run_trace "$TMP_DIR/c1.txt" "$WS/core" || { cat "$TMP_DIR/c1.txt" >&2; fail "cold run"; }
expect_line "$TMP_DIR/c1.txt" "[cas] testres=core hit=0 miss=2 impure=0" "cold"
[ "$(n_entries)" = "2" ] || fail "cold run wrote $(n_entries) testres entries, want 2"
run_trace "$TMP_DIR/c2.txt" "$WS/core" || { cat "$TMP_DIR/c2.txt" >&2; fail "warm run"; }
expect_line "$TMP_DIR/c2.txt" "[cas] testres=core hit=2 miss=0 impure=0" "warm"
reject_line "$TMP_DIR/c2.txt" '^\[test\] (bins built|run=)' "warm all-hit run linked or started a test binary"
expect_line "$TMP_DIR/c2.txt" "test core::core_fib ... ok" "warm text"
expect_line "$TMP_DIR/c2.txt" "test result: ok. 2 passed; 0 failed" "warm summary"
grep -E '^testres:[0-9a-f]{64}	8	' "$CAS/index.tsv" > /dev/null || fail "testres: rows missing from index.tsv"

echo "=== [2/8] broken tested function: MISS and FAIL, never a stale pass ==="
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

echo "=== [3/8] one edited function MISSes only the tests reaching it ==="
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

echo "=== [4/8] World, clock, mutable global, extern \"C\" and failing tests are never cached ==="
run_trace "$TMP_DIR/m1.txt" "$WS/mixed" || { cat "$TMP_DIR/m1.txt" >&2; fail "mixed cold"; }
expect_line "$TMP_DIR/m1.txt" "[cas] testres=mixed hit=0 miss=1 impure=4" "mixed cold"
grep -E '^\[cas\] testres-impure=mixed reason=' "$TMP_DIR/m1.txt" > /dev/null || { cat "$TMP_DIR/m1.txt" >&2; fail "mixed cold: missing testres-impure reason"; }
run_trace "$TMP_DIR/m2.txt" "$WS/mixed" || { cat "$TMP_DIR/m2.txt" >&2; fail "mixed warm"; }
expect_line "$TMP_DIR/m2.txt" "[cas] testres=mixed hit=1 miss=0 impure=4" "mixed warm"
grep -E '^\[cas\] testres-impure=mixed reason=' "$TMP_DIR/m2.txt" > /dev/null || { cat "$TMP_DIR/m2.txt" >&2; fail "mixed warm: missing testres-impure reason"; }
expect_line "$TMP_DIR/m2.txt" "[test] bins built=" "impure tests still link and run"
expect_line "$TMP_DIR/m2.txt" "hello from world test" "World test ran again"
for t in m_pure m_clock m_world m_mut_global m_extern; do
  expect_line "$TMP_DIR/m2.txt" "test mixed::$t ... ok" "mixed order"
done
# Text order is the source order, cached and run tests interleaved.
grep -E '^test mixed::' "$TMP_DIR/m2.txt" | sed 's/ \.\.\..*//' > "$TMP_DIR/m2.order"
printf 'test mixed::m_pure\ntest mixed::m_clock\ntest mixed::m_world\ntest mixed::m_mut_global\ntest mixed::m_extern\n' > "$TMP_DIR/want.order"
cmp -s "$TMP_DIR/m2.order" "$TMP_DIR/want.order" || fail "mixed result order changed"

echo "=== [5/8] --no-test-cache / PION_NO_TEST_CACHE=1 / --no-run bypass; --events replays testres ==="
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
run_trace "$TMP_DIR/n4.txt" --events "$TMP_DIR/ev.jsonl" --no-test-cache "$WS/core" || fail "--events --no-test-cache"
reject_line "$TMP_DIR/n4.txt" 'testres=' "--events --no-test-cache consulted testres"
[ "$(n_entries)" = "$before" ] || fail "a bypassed run wrote testres entries"

check_events_py='
import json, sys
path, exp_pkgs, exp_total, exp_passed, exp_failed, exp_iso, exp_units = sys.argv[1:]
exp_pkgs = json.loads(exp_pkgs)
exp_total, exp_passed, exp_failed = int(exp_total), int(exp_passed), int(exp_failed)
exp_iso = exp_iso == "1"
exp_units = json.loads(exp_units)
raw = open(path, "rb").read()
assert raw.endswith(b"\n"), raw
rows = [json.loads(line) for line in raw[:-1].split(b"\n")]
assert all(type(r["ts_ms"]) is int for r in rows), rows
first, last = rows[0], rows[-1]
assert first["event"] == "run_start" and first["target"] == "native", first
assert first["isolate"] is exp_iso and first["jobs"] > 0, first
assert first["packages"] == exp_pkgs, (first["packages"], exp_pkgs)
assert first["total"] == exp_total == last["total"], (first, last)
assert first["build_ms"] == last["build_ms"] >= 0 and last["run_ms"] >= 0, (first, last)
assert last["event"] == "summary" and last["ok"] == (exp_failed == 0), last
assert last["passed"] == exp_passed and last["failed"] == exp_failed, last
starts, done = {}, {}
for r in rows[1:-1]:
    u = r["unit"]
    assert r["pkg"] in first["packages"], r
    assert len(r["indices"]) == len(r["tests"]) > 0, r
    if r["event"] == "unit_start":
        assert u not in starts, r
        starts[u] = r
    else:
        assert r["event"] == "unit_done" and u not in done, r
        assert type(r["duration_ms"]) is int and r["duration_ms"] >= 0, r
        for k in ("pkg", "indices", "tests", "phase"):
            assert starts[u][k] == r[k], (starts[u], r)
        assert r["ok"] == (r["passed"] == len(r["tests"])), r
        done[u] = r
assert starts.keys() == done.keys(), rows
assert sum(d["passed"] for d in done.values()) == exp_passed, rows
assert sum(d["failed"] for d in done.values()) == exp_failed, rows
assert sum(d["rerun"] for d in done.values()) == last["isolated_reruns"], rows
got = [(d["phase"], d["pkg"], d["indices"], d["tests"], d["ok"], d["passed"], d["failed"], d["rerun"]) for d in done.values()]
assert got == [tuple(x) for x in exp_units], (got, exp_units)
'

# Warm all-hit package with --events: zero links and starts, replayed unit.
run_trace "$TMP_DIR/ev_hit.txt" --events "$TMP_DIR/ev_hit.jsonl" "$WS/core" || { cat "$TMP_DIR/ev_hit.txt" >&2; fail "--events warm hit"; }
expect_line "$TMP_DIR/ev_hit.txt" "[cas] testres=core hit=2 miss=0 impure=0" "--events warm hit"
reject_line "$TMP_DIR/ev_hit.txt" '^\[test\] (bins built|run=)' "--events warm all-hit linked or started a test binary"
python3 -S -c "$check_events_py" "$TMP_DIR/ev_hit.jsonl" '["core"]' 2 2 0 0 \
  '[["run","core",[0,1],["core_fib","core_triple"],true,2,0,0]]' || fail "--events warm hit JSONL"

# Warm all-hit with --isolate: one unit per test.
run_trace "$TMP_DIR/ev_iso.txt" --isolate --events "$TMP_DIR/ev_iso.jsonl" "$WS/core" || { cat "$TMP_DIR/ev_iso.txt" >&2; fail "--events --isolate warm hit"; }
expect_line "$TMP_DIR/ev_iso.txt" "[cas] testres=core hit=2 miss=0 impure=0" "--events --isolate warm hit"
reject_line "$TMP_DIR/ev_iso.txt" '^\[test\] (bins built|run=)' "--events --isolate warm all-hit linked or started a test binary"
python3 -S -c "$check_events_py" "$TMP_DIR/ev_iso.jsonl" '["core"]' 2 2 0 1 \
  '[["run","core",[0],["core_fib"],true,1,0,0],["run","core",[1],["core_triple"],true,1,0,0]]' || fail "--events --isolate warm hit JSONL"

# Mixed order: all-hit (`core`), partial-hit (`mixed`), all-hit (`app`).
PION_CAS_TRACE=1 "$PIONC" test --json --events "$TMP_DIR/ev_mix.jsonl" "$WS/core" "$WS/mixed" "$WS/app" > "$TMP_DIR/ev_mix.a.json" 2> "$TMP_DIR/ev_mix.trace" ||
  { cat "$TMP_DIR/ev_mix.trace" "$TMP_DIR/ev_mix.a.json" >&2; fail "--events mixed workspace"; }
"$PIONC" test --json --no-test-cache "$WS/core" "$WS/mixed" "$WS/app" > "$TMP_DIR/ev_mix.b.json" 2> /dev/null || fail "--no-test-cache mixed workspace"
cmp -s "$TMP_DIR/ev_mix.a.json" "$TMP_DIR/ev_mix.b.json" || fail "--events mixed JSON differs from --no-test-cache"
expect_line "$TMP_DIR/ev_mix.trace" "[cas] testres=core hit=2 miss=0 impure=0" "--events mixed core"
expect_line "$TMP_DIR/ev_mix.trace" "[cas] testres=mixed hit=1 miss=0 impure=4" "--events mixed mixed"
expect_line "$TMP_DIR/ev_mix.trace" "[cas] testres=app hit=3 miss=0 impure=0" "--events mixed app"
python3 -S -c "$check_events_py" "$TMP_DIR/ev_mix.jsonl" '["core","mixed","app"]' 10 10 0 0 \
  '[["run","core",[0,1],["core_fib","core_triple"],true,2,0,0],["run","mixed",[0],["m_pure"],true,1,0,0],["run","app",[0,1,2],["app_fib","app_triple","app_table"],true,3,0,0],["run","mixed",[1,2,3,4],["m_clock","m_world","m_mut_global","m_extern"],true,4,0,0]]' ||
  fail "--events mixed JSONL"

# Cold --events writes testres/, second --events hits with zero links/starts.
EV_COLD_CAS="$TMP_DIR/ev_cold_cas"
mkdir -p "$EV_COLD_CAS"
(
  PION_CACHE_DIR="$EV_COLD_CAS"
  export PION_CACHE_DIR
  run_trace "$TMP_DIR/ev_c1.txt" --events "$TMP_DIR/ev_c1.jsonl" "$WS/core" || { cat "$TMP_DIR/ev_c1.txt" >&2; fail "--events cold"; }
  expect_line "$TMP_DIR/ev_c1.txt" "[cas] testres=core hit=0 miss=2 impure=0" "--events cold"
  run_trace "$TMP_DIR/ev_c2.txt" --events "$TMP_DIR/ev_c2.jsonl" "$WS/core" || { cat "$TMP_DIR/ev_c2.txt" >&2; fail "--events cold->warm"; }
  expect_line "$TMP_DIR/ev_c2.txt" "[cas] testres=core hit=2 miss=0 impure=0" "--events cold->warm"
  reject_line "$TMP_DIR/ev_c2.txt" '^\[test\] (bins built|run=)' "--events cold->warm linked or started a test binary"
)
python3 -S -c "$check_events_py" "$TMP_DIR/ev_c2.jsonl" '["core"]' 2 2 0 0 \
  '[["run","core",[0,1],["core_fib","core_triple"],true,2,0,0]]' || fail "--events cold->warm JSONL"

# Partial hit + failing test under --events: cached test replays, failure runs and is not cached.
sed 's/fib(n - 1) + fib(n - 2)/fib(n - 1) + fib(n - 2) + 1/' "$TMP_DIR/core_lib.orig" > "$WS/core/lib.pion"
before="$(n_entries)"
if run_trace "$TMP_DIR/ev_fail.txt" --events "$TMP_DIR/ev_fail.jsonl" "$WS/core"; then
  cat "$TMP_DIR/ev_fail.txt" >&2
  fail "--events broken fib must fail"
fi
expect_line "$TMP_DIR/ev_fail.txt" "[cas] testres=core hit=1 miss=1 impure=0" "--events broken fib"
[ "$(n_entries)" = "$before" ] || fail "--events failing test wrote a testres entry"
python3 -S -c "$check_events_py" "$TMP_DIR/ev_fail.jsonl" '["core"]' 2 1 1 0 \
  '[["run","core",[1],["core_triple"],true,1,0,0],["run","core",[0],["core_fib"],false,0,1,0]]' ||
  fail "--events broken fib JSONL"
cp "$TMP_DIR/core_lib.orig" "$WS/core/lib.pion"

echo "=== [6/8] multi-round differential: testres vs --no-test-cache ==="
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

echo "=== [7/8] cache governance: pack-ci keeps testres unless --drop-testres, clear removes it ==="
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


echo "=== [8/8] sliced reach rebuilds and static testres exclusions ==="
# A build populates object manifests but no reach sidecars. Exercise both
# sides of the per-selection gate with disjoint dependency closures.
R="$TMP_DIR/rebuild"
mkdir -p "$R" "$R/shadow"
printf '[workspace]\nmembers = ["bigdep", "bigapp", "cdep", "capp"]\n' > "$R/pion.toml"
for pkg in bigdep bigapp cdep capp; do
  mkdir "$R/$pkg"
  printf '[package]\nname = "%s"\nversion = "0.1.0"\n' "$pkg" > "$R/$pkg/pion.toml"
done
for prefix in big c; do
  dep=${prefix}dep
  app=${prefix}app
  printf '\n[dependencies]\n%s = { path = "../%s" }\n' "$dep" "$dep" >> "$R/$app/pion.toml"
  wf > "$R/$app/main.pion" <<EOF
import "$dep"
pub fn main() -> Int { $dep::value0() }
test "value" { if $dep::value0() != 0 { panic("value") } }
EOF
done
printf 'pub fn value0() -> Int { 0 }\n' > "$R/cdep/lib.pion"
printf '\n[link.test]\nc_sources = ["stub.c"]\n' >> "$R/capp/pion.toml"
printf 'int stub(void) { return 42; }\n' > "$R/capp/stub.c"
i=0
while [ "$i" -lt 120 ]; do
  printf 'pub fn value%s() -> Int { %s }\n' "$i" "$i" > "$R/bigdep/f$i.pion"
  i=$((i + 1))
done
unset PION_KEEP_NATIVE_SSA PION_VERIFY_MONO_CANON
log="$TMP_DIR/rebuild.log"
trace_release() {
  run_trace "$log" --release "$@" || { cat "$log" >&2; fail "test $*"; }
  reject_line "$log" reach_mismatch "$*"
}
snapshot() {
  trace_release --write-reach "$R/$1.json" "$R/$2"
  python3 -SI - "$R/$1.json" "$2" <<'PY'
import json, sys
snap = json.load(open(sys.argv[1]))
assert snap["verified"] and any(p["package"] == sys.argv[2] and p["tests"] for p in snap["packages"]), snap
PY
}
export PION_CACHE_DIR="$TMP_DIR/slices"
"$PIONC" build --release -o "$R/program" "$R/bigapp"
no_sidecars build
trace_release "$R/bigapp"
expect_line "$log" "pkg=bigdep REBUILD_REACH" slices
expect_line "$log" "testres=bigapp hit=0 miss=1 impure=0" slices
[ "$(find "$PION_CACHE_DIR/ssa" -name '*.reach' | wc -l)" -ge 4 ] || fail "missing sliced sidecars"
trace_release "$R/bigapp"
reject_line "$log" REBUILD_REACH warm
expect_line "$log" "testres=bigapp hit=1 miss=0 impure=0" warm
snapshot warm bigapp
PION_CACHE_DIR="$TMP_DIR/cold"
snapshot cold bigapp

PION_CACHE_DIR="$TMP_DIR/native"
for app in bigapp capp; do
  "$PIONC" build --release -o "$R/program" "$R/$app"
done
no_sidecars native-build
uncached() {
  name="$1"
  shift
  trace_release "$R/$name" "$@"
  reject_line "$log" REBUILD_REACH "$name"
  grep -E "testres=$name hit=0 miss=0 impure=1 reason=(opaque_native|link_input_incomplete)" "$log" >/dev/null ||
    { cat "$log" >&2; fail "missing native skip for $name"; }
  no_sidecars "$name"
}
uncached capp
uncached capp
case "$(uname -s)" in
  Linux|Darwin)
    uncached bigapp -l m
    # A safe, empty library search directory would still be cacheable.
    : > "$R/shadow/unrelated.o"
    (LIBRARY_PATH="$R/shadow"; export LIBRARY_PATH; uncached bigapp)
    expect_line "$log" "reason=link_input_incomplete" LIBRARY_PATH
    # Verified plain static `[link].objects` remains opaque for `testres/`.
    mkdir -p "$R/objapp"
    cat > "$R/objapp/val.c" <<'EOF'
#include <stdint.h>
int64_t objapp_val(void) { return 7; }
EOF
    cc -c "$R/objapp/val.c" -o "$R/objapp/val.o"
    cat > "$R/objapp/pion.toml" <<'EOF'
[package]
name = "objapp"
version = "0.1.0"

[link]
objects = ["val.o"]
EOF
    cat > "$R/objapp/main.pion" <<'EOF'
extern "C" fn objapp_val() -> Int64 = "objapp_val"
test "t_obj" { if (unsafe { objapp_val() }) != 7L { panic("bad") } }
EOF
    trace_release "$R/objapp"
    expect_line "$log" "testres=objapp hit=0 miss=0 impure=1 reason=opaque_native" objapp
    no_sidecars objapp
    ;;
esac
# Force both test objects down the worker path while keeping the dependency hits.
for app in bigapp capp; do
  printf 'test "second" { if 1 != 1 { panic("second") } }\n' >> "$R/$app/main.pion"
done
trace_release --jobs 2 "$R/bigapp" "$R/capp"
expect_line "$log" "pkg=bigdep REBUILD_REACH" mixed
reject_line "$log" '(pkg=cdep|testmeta=capp) REBUILD_REACH' mixed
trace_release "$R/bigapp" "$R/capp"
expect_line "$log" "testres=bigapp hit=2 miss=0 impure=0" mixed
reject_line "$log" REBUILD_REACH mixed-warm
snapshot native capp
expect_line "$log" "pkg=cdep REBUILD_REACH" explicit
expect_line "$log" "testmeta=capp REBUILD_REACH" explicit
PION_CAS_TRACE=1 "$PIONC" test --release --json --affected-from "$R/native.json" "$R/capp" > "$R/selected.json" 2> "$log"
reject_line "$log" reach_mismatch affected
python3 -SI - "$R/selected.json" "$R/native.json" <<'PY'
import json, sys
result = json.load(open(sys.argv[1]))
assert result["ok"] and result["selection"]["baseline"] == sys.argv[2], result
PY

# A selected executable is part of every test process's environment.
PION_CACHE_DIR="$TMP_DIR/bins"
printf '\n[test]\nbuild_bin = true\n' >> "$R/capp/pion.toml"
trace_release "$R/bigapp" "$R/capp"
expect_line "$log" "testres=bigapp hit=0 miss=0 impure=2 reason=test_build_bin" build-bin
reject_line "$log" REBUILD_REACH build-bin
no_sidecars build-bin

# A `--release` pure test that allocates RC heap values (triggering `inline_rc`'s
# cached `%_rc_tid` prologue) must stay pure.
mkdir -p "$R/rcmem"
cat > "$R/rcmem/pion.toml" <<'EOF'
[package]
name = "rcmem"
version = "0.1.0"
EOF
cat > "$R/rcmem/main.pion" <<'EOF'
fn build_label(items : Array[String]) -> String {
  let mut acc = ""
  let mut i = 0
  while i < items.length() {
    acc = acc + items[i] + ":"
    i = i + 1
  }
  acc
}

test "rc_prologue_pure" {
  let items = ["alpha", "beta#1", "gamma"]
  let s = build_label(items)
  if !s.contains("#") {
    panic("missing #")
  }
}
EOF
trace_release "$R/rcmem"
expect_line "$log" "testres=rcmem hit=0 miss=1 impure=0" rcmem-cold
trace_release "$R/rcmem"
expect_line "$log" "testres=rcmem hit=1 miss=0 impure=0" rcmem-warm
reject_line "$log" '\[test\] bins built=' rcmem-warm

# Value-key Map[Int, String] and Map[Pair, Int] tests stay pure via per-node
# `$pion_vmap_*` exemption, while direct `ptr_alloc`/`ptr_free` calls stay impure.
mkdir -p "$R/vmap_pure"
cat > "$R/vmap_pure/pion.toml" <<'EOF'
[package]
name = "vmap_pure"
version = "0.1.0"
EOF
cat > "$R/vmap_pure/main.pion" <<'EOF'
pub struct Pair {
  a : Int
  b : Int
}

test "vmap_pure_ops" {
  let ms : Map[Int, String] = Map::new()
  let mut i = 0
  while i < 24 {
    ms.set(i, i.to_string())
    i = i + 1
  }
  let ms2 = ms.copy()
  if ms2.get(5) != Some("5") {
    panic("bad ms2")
  }
  let mp : Map[Pair, Int] = Map::new()
  let mut j = 0
  while j < 24 {
    mp.set(Pair::{ a: j, b: j + 1 }, j * 2)
    j = j + 1
  }
  let mp2 = mp.copy()
  if mp2.get(Pair::{ a: 7, b: 8 }) != Some(14) {
    panic("bad mp2")
  }
}
EOF
trace_release "$R/vmap_pure"
expect_line "$log" "testres=vmap_pure hit=0 miss=1 impure=0" vmap-pure-cold
trace_release "$R/vmap_pure"
expect_line "$log" "testres=vmap_pure hit=1 miss=0 impure=0" vmap-pure-warm
reject_line "$log" '\[test\] bins built=' vmap-pure-warm

mkdir -p "$R/raw_ptr_impure"
cat > "$R/raw_ptr_impure/pion.toml" <<'EOF'
[package]
name = "raw_ptr_impure"
version = "0.1.0"
EOF
cat > "$R/raw_ptr_impure/main.pion" <<'EOF'
test "raw_ptr_alloc_free" {
  let p = unsafe { ptr_alloc(16L) }
  unsafe { ptr_free(p) }
}
EOF
trace_release "$R/raw_ptr_impure"
expect_line "$log" "testres=raw_ptr_impure hit=0 miss=0 impure=1" raw-ptr-impure
expect_line "$log" "[cas] testres-impure=raw_ptr_impure reason=ext:pion_ptr_alloc" raw-ptr-impure-reason
}

tr_group_2() {
echo "=== [9/9] >=8k-line sliced unit reach rebuild and unsliced fallback ==="
# A grouped unit with >=8,000 emit-weight lines triggers `pkg_emit_sliced`.
# Rebuilding missing `.reach` sidecars must match sliced release/dev manifests
# without touching `.pack`/`.rec`, and fall back to unsliced when a prior
# `syms=true` (`--profile=alloc`) or `PION_KEEP_NATIVE_SSA=1` build left one.
S="$TMP_DIR/sliced_8k"
mkdir -p "$S"
# Release sliced build -> rebuild with --jobs 1 and --jobs 4 (no .pack/.rec written).
for jobs in 1 4; do
  export PION_CACHE_DIR="$S/cas_rel_j$jobs"
  mkdir -p "$PION_CACHE_DIR"
  PION_CAS_TRACE=1 "$PIONC" build --release --jobs "$jobs" -o "$S/sapp_rel" "$SHARED_S/ws/sapp" > "$S/build_rel_j$jobs.log" 2>&1 ||
    { cat "$S/build_rel_j$jobs.log" >&2; fail "sliced release build j=$jobs"; }
  expect_line "$S/build_rel_j$jobs.log" "[cas] slices=sdep__" "sliced-rel-build-j$jobs"
  no_sidecars "sliced-rel-build-j$jobs"
  find "$PION_CACHE_DIR" \( -name '*.pack' -o -name '*.rec' \) -delete
  PION_CAS_TRACE=1 "$PIONC" test --release --jobs "$jobs" --json --write-reach "$S/snap_rel_j$jobs.json" "$SHARED_S/ws/sapp" > "$S/rel_j$jobs.json" 2> "$S/rel_j$jobs.log" ||
    { cat "$S/rel_j$jobs.log" "$S/rel_j$jobs.json" >&2; fail "sliced release test j=$jobs"; }
  reject_line "$S/rel_j$jobs.log" reach_mismatch "sliced-rel-j$jobs"
  expect_line "$S/rel_j$jobs.log" "pkg=sdep HIT" "sliced-rel-j$jobs-hit"
  expect_line "$S/rel_j$jobs.log" "pkg=sdep REBUILD_REACH" "sliced-rel-j$jobs-rebuild"
  expect_line "$S/rel_j$jobs.log" "[cas] slices=sdep__" "sliced-rel-j$jobs-slices"
  check_reach_written "$S/rel_j$jobs.json" "sliced-rel-j$jobs"
  [ -z "$(find "$PION_CACHE_DIR" \( -name '*.pack' -o -name '*.rec' \) -print)" ] ||
    fail "sliced-rel-j$jobs wrote pack/rec during reach rebuild"
  [ "$(find "$PION_CACHE_DIR/ssa" -name '*.reach' | wc -l | tr -d ' ')" -ge 1 ] ||
    fail "sliced-rel-j$jobs missing .reach sidecars"
done
# Dev sliced build -> rebuild.
export PION_CACHE_DIR="$S/cas_dev"
mkdir -p "$PION_CACHE_DIR"
PION_CAS_TRACE=1 "$PIONC" build -o "$S/sapp_dev" "$SHARED_S/ws/sapp" > "$S/build_dev.log" 2>&1 ||
  { cat "$S/build_dev.log" >&2; fail "sliced dev build"; }
expect_line "$S/build_dev.log" "[cas] slices=sdep__" "sliced-dev-build"
no_sidecars "sliced-dev-build"
PION_CAS_TRACE=1 "$PIONC" test --json --write-reach "$S/snap_dev.json" "$SHARED_S/ws/sapp" > "$S/dev.json" 2> "$S/dev.log" ||
  { cat "$S/dev.log" "$S/dev.json" >&2; fail "sliced dev test"; }
reject_line "$S/dev.log" reach_mismatch "sliced-dev"
expect_line "$S/dev.log" "pkg=sdep HIT" "sliced-dev-hit"
expect_line "$S/dev.log" "pkg=sdep REBUILD_REACH" "sliced-dev-rebuild"
expect_line "$S/dev.log" "[cas] slices=sdep__" "sliced-dev-slices"
check_reach_written "$S/dev.json" "sliced-dev"
# syms=true (--profile=alloc) build skips slicing under the same package key;
# reach rebuild tries slicing, detects mismatch, and falls back to unsliced.
export PION_CACHE_DIR="$S/cas_syms"
mkdir -p "$PION_CACHE_DIR"
PION_CAS_TRACE=1 "$PIONC" build --release --profile=alloc -o "$S/sapp_prof" "$SHARED_S/ws/sapp" > "$S/build_syms.log" 2>&1 ||
  { cat "$S/build_syms.log" >&2; fail "syms release build"; }
reject_line "$S/build_syms.log" '\[cas\] slices=sdep__' "syms-build-unsliced"
no_sidecars "syms-build"
PION_CAS_TRACE=1 "$PIONC" test --release --json --write-reach "$S/snap_syms.json" "$SHARED_S/ws/sapp" > "$S/syms.json" 2> "$S/syms.log" ||
  { cat "$S/syms.log" "$S/syms.json" >&2; fail "syms fallback test"; }
reject_line "$S/syms.log" reach_mismatch "syms-fallback"
expect_line "$S/syms.log" "pkg=sdep HIT" "syms-fallback-hit"
expect_line "$S/syms.log" "pkg=sdep REBUILD_REACH" "syms-fallback-rebuild"
expect_line "$S/syms.log" "[cas] slices=sdep__" "syms-fallback-tried-slices"
check_reach_written "$S/syms.json" "syms-fallback"
# Ungrouped PION_KEEP_NATIVE_SSA=1 build -> normal reach rebuild falls back to sc=1.
export PION_CACHE_DIR="$S/cas_keep"
mkdir -p "$PION_CACHE_DIR"
PION_KEEP_NATIVE_SSA=1 PION_CAS_TRACE=1 "$PIONC" build --release -o "$S/sapp_keep" "$SHARED_S/ws/sapp" > "$S/build_keep.log" 2>&1 ||
  { cat "$S/build_keep.log" >&2; fail "keep_native_ssa build"; }
reject_line "$S/build_keep.log" '\[cas\] slices=sdep__' "keep-build-unsliced"
no_sidecars "keep-build"
PION_CAS_TRACE=1 "$PIONC" test --release --json --write-reach "$S/snap_keep.json" "$SHARED_S/ws/sapp" > "$S/keep.json" 2> "$S/keep.log" ||
  { cat "$S/keep.log" "$S/keep.json" >&2; fail "keep_native_ssa fallback test"; }
reject_line "$S/keep.log" reach_mismatch "keep-fallback"
expect_line "$S/keep.log" "pkg=sdep HIT" "keep-fallback-hit"
expect_line "$S/keep.log" "pkg=sdep REBUILD_REACH" "keep-fallback-rebuild"
check_reach_written "$S/keep.json" "keep-fallback"

echo "=== [10/10] .reach pin-before-publish, osha HIT order, profile rebuild & diagnostics ==="
P="$TMP_DIR/reach_pin"
mkdir -p "$P/osha_ws/obig" "$P/osha_ws/osmall"

# 10a: P0-1 parallel multi-pkg testmeta MISS writes private .reach.tmp.* and
# survives concurrent eviction before main thread pins, flushes, and publishes.
CAS10A="$P/cas10a"
mkdir -p "$CAS10A" "$P/bar1"
mkfifo "$P/bar1/ready.fifo" "$P/bar1/release.fifo"
PION_CACHE_DIR="$CAS10A" "$PIONC" test --jobs 2 --json --write-reach "$P/a_snap1.json" "$SHARED_P/ws" > "$P/a1.json" 2> "$P/a1.log" ||
  { cat "$P/a1.log" "$P/a1.json" >&2; fail "10a warm"; }
check_reach_written "$P/a1.json" "10a-warm"
A_OKEYS="$(find "$CAS10A/testbin" -maxdepth 1 -name '*.reach' -exec basename {} .reach \; | sort)"
[ "$(printf '%s\n' "$A_OKEYS" | grep -c .)" = "2" ] || fail "10a expected 2 .reach files, got: $A_OKEYS"
rp_age_index "$CAS10A/index.tsv" ".reach"
rm -f "$CAS10A/testmeta"/*.tsv
PION_CACHE_DIR="$CAS10A" PION_CAS_TRACE=1 PION_TEST_REACH_AFTER_WORKERS_PAUSE="$P/bar1" \
  "$PIONC" test --jobs 2 --json --write-reach "$P/a_snap2.json" "$SHARED_P/ws" > "$P/a2.json" 2> "$P/a2.log" &
A2_PID=$!
rp_wait_fifo "$P/bar1/ready.fifo" "$A2_PID" || fail "10a wait fifo"
N_TMP="$(find "$CAS10A/testbin" -maxdepth 1 -name '*.reach.tmp.*' | wc -l | tr -d ' ')"
[ "$N_TMP" = "2" ] || { rp_release_fifo "$P/bar1/release.fifo" || true; wait "$A2_PID" || true; fail "10a expected 2 private .reach.tmp.*, got $N_TMP"; }
PION_CACHE_DIR="$CAS10A" PION_CACHE_MAX_KB=1 "$PIONC" test --no-run "$SHARED_P/peer" > "$P/peer.log" 2>&1 ||
  { rp_release_fifo "$P/bar1/release.fifo" || true; wait "$A2_PID" || true; cat "$P/peer.log" >&2; fail "10a peer evict"; }
for ok in $A_OKEYS; do
  [ ! -e "$CAS10A/testbin/$ok.reach" ] || { rp_release_fifo "$P/bar1/release.fifo" || true; wait "$A2_PID" || true; fail "10a peer failed to evict pre-existing $ok.reach"; }
done
N_TMP2="$(find "$CAS10A/testbin" -maxdepth 1 -name '*.reach.tmp.*' | wc -l | tr -d ' ')"
[ "$N_TMP2" = "2" ] || { rp_release_fifo "$P/bar1/release.fifo" || true; wait "$A2_PID" || true; fail "10a peer removed private .reach.tmp.* (left $N_TMP2)"; }
rp_release_fifo "$P/bar1/release.fifo" || fail "10a release fifo"
wait "$A2_PID" || { cat "$P/a2.log" "$P/a2.json" >&2; fail "10a parallel miss after peer eviction"; }
check_reach_written "$P/a2.json" "10a-after-evict"
for ok in $A_OKEYS; do
  [ -s "$CAS10A/testbin/$ok.reach" ] || fail "10a missing published $ok.reach"
done
rp_assert_no_reach_tmp "$CAS10A/testbin" "10a"

# 10b: P0-2 serial testmeta MISS flushes pin before writing shared .reach.
CAS10B="$P/cas10b"
mkdir -p "$CAS10B" "$P/bar2"
mkfifo "$P/bar2/ready.fifo" "$P/bar2/release.fifo"
PION_CACHE_DIR="$CAS10B" PION_TEST_REACH_BEFORE_SIDECAR_WRITE_PAUSE="$P/bar2" \
  "$PIONC" test --jobs 1 --json --write-reach "$P/b_snap.json" "$SHARED_P/ws/pa" > "$P/b1.json" 2> "$P/b1.log" &
B1_PID=$!
rp_lock_assert_blocked "$CAS10B" "$P/bar2/ready.fifo" "$P/bar2/release.fifo" "$B1_PID" '^testbin:[0-9a-f]{64}\.reach$' "$CAS10B/testbin" ".reach" "10b" ||
  { wait "$B1_PID" || true; fail "10b lock-serialized publish"; }
wait "$B1_PID" || { cat "$P/b1.log" "$P/b1.json" >&2; fail "10b serial miss"; }
check_reach_written "$P/b1.json" "10b-serial"
rp_assert_no_reach_tmp "$CAS10B/testbin" "10b"

# 10c: P0-3 testmeta HIT pins and verifies testbin:<okey>.reach and chunk
# manifests before flushing tm_osha_keys under PION_CACHE_MAX_KB=1.
CAS10C="$P/cas10c"
mkdir -p "$CAS10C"
wf > "$P/osha_ws/pion.toml" <<'EOF'
[workspace]
members = ["obig", "osmall"]
EOF
wf > "$P/osha_ws/obig/pion.toml" <<'EOF'
[package]
name = "obig"
version = "0.1.0"
EOF
python3 -SI - "$P/osha_ws/obig/lib.pion" <<'PY'
import sys
n_fns = 2400
lines = []
for i in range(n_fns):
    vis = "pub " if i % 2 == 0 else ""
    lines.append(f'{vis}fn helper_{i}(x : Int) -> Int {{')
    lines.append(f'  let s = "obig_fn_{i}_" + x.to_string()')
    lines.append(f'  let mut acc = x + {i * 7 + 3}')
    lines.append('  let mut k = 0')
    lines.append('  while k < 4 {')
    lines.append('    acc = (acc * 31 + s.length() + k) % 1000003')
    lines.append(f'    if acc % 7 == 3 {{ acc = acc + "pad_{i}".length() }}')
    lines.append('    k = k + 1')
    lines.append('  }')
    lines.append('  acc')
    lines.append('}')
lines.append("pub fn sum_helpers(x : Int) -> Int {")
lines.append("  let mut s = helper_0(x) & 255")
lines.append("  if x < 0 {")
for i in range(1, n_fns):
    lines.append(f"    s = s + (helper_{i}(x) & 255)")
lines.append("  }")
lines.append("  s + 1")
lines.append("}")
lines.append('test "obig_ok" {')
lines.append('  if sum_helpers(7) <= 0 { panic("obig") }')
lines.append('}')
open(sys.argv[1], "w", encoding="utf-8").write("\n".join(lines) + "\n")
PY
wf > "$P/osha_ws/osmall/pion.toml" <<'EOF'
[package]
name = "osmall"
version = "0.1.0"
EOF
wf > "$P/osha_ws/osmall/lib.pion" <<'EOF'
test "osmall_ok" {
  if 1 + 1 != 2 { panic("osmall") }
}
EOF
PION_CACHE_DIR="$CAS10C" "$PIONC" test --jobs 2 --json --write-reach "$P/c_snap1.json" "$P/osha_ws" > "$P/c1.json" 2> "$P/c1.log" ||
  { cat "$P/c1.log" "$P/c1.json" >&2; fail "10c warm"; }
check_reach_written "$P/c1.json" "10c-warm"
[ -n "$(find "$CAS10C/obj" -maxdepth 1 -name '*.objs' -print 2>/dev/null || true)" ] || fail "10c expected chunked manifest .objs"
rm -f "$CAS10C/obj"/*.osha
# Age .reach so unpinned eviction under PION_CACHE_MAX_KB=1 removes it first.
rp_age_index "$CAS10C/index.tsv" ".reach"
mkdir -p "$P/bar_osha"
mkfifo "$P/bar_osha/ready.fifo" "$P/bar_osha/release.fifo"
PION_CACHE_DIR="$CAS10C" PION_CACHE_MAX_KB=1 PION_TEST_STAT_RACY_MS=0 PION_CAS_TRACE=1 \
  PION_TEST_CAS_BATCH_PIN_BARRIER="$P/bar_osha" PION_TEST_CAS_BATCH_PIN_PREFIX="testmeta:" \
  "$PIONC" test --jobs 2 --json --write-reach "$P/c_snap2.json" "$P/osha_ws" > "$P/c2.json" 2> "$P/c2.log" &
C2_PID=$!
rp_wait_fifo "$P/bar_osha/ready.fifo" "$C2_PID" || fail "10c wait fifo"
C_REACH_N="$(find "$CAS10C/testbin" -maxdepth 1 -name '*.reach' | wc -l | tr -d ' ')"
[ "$C_REACH_N" = "2" ] || { rp_release_fifo "$P/bar_osha/release.fifo" || true; wait "$C2_PID" || true; fail "10c expected 2 .reach files still present at batch pin (got $C_REACH_N)"; }
[ -z "$(find "$CAS10C/obj" -maxdepth 1 -name '*.osha' -print 2>/dev/null || true)" ] ||
  { rp_release_fifo "$P/bar_osha/release.fifo" || true; wait "$C2_PID" || true; fail "10c .osha flush ran before batch pin"; }
C_PIN_N="$(cat "$CAS10C"/pins/*.pin | grep -cE '^testbin:[0-9a-f]{64}\.reach$' || true)"
[ "$C_PIN_N" = "2" ] || { rp_release_fifo "$P/bar_osha/release.fifo" || true; wait "$C2_PID" || true; fail "10c expected 2 pinned .reach keys at batch pin (got $C_PIN_N)"; }
rp_release_fifo "$P/bar_osha/release.fifo" || fail "10c release fifo"
wait "$C2_PID" || { cat "$P/c2.log" "$P/c2.json" >&2; fail "10c hit with osha flush"; }
check_reach_written "$P/c2.json" "10c-hit-osha"
expect_line "$P/c2.log" "testmeta=obig HIT" "10c-obig-hit"
expect_line "$P/c2.log" "testmeta=osmall HIT" "10c-osmall-hit"
reject_line "$P/c2.log" "REBUILD_REACH" "10c-no-self-evict-reach"
rp_assert_no_reach_tmp "$CAS10C/testbin" "10c"
}

tr_group_3() {
P="$TMP_DIR/reach_pin"
mkdir -p "$P"
# 10d: P0-4 reach_drv rebuild pin-before-write, prof_mask parity, and P1 diagnostics.
CAS10D="$P/cas10d"
mkdir -p "$CAS10D" "$P/bar3"
mkfifo "$P/bar3/ready.fifo" "$P/bar3/release.fifo"
PION_CACHE_DIR="$CAS10D" "$PIONC" test --release --profile=alloc --json --write-reach "$P/d_snap1.json" "$SHARED_P/ws/pa" > "$P/d1.json" 2> "$P/d1.log" ||
  { cat "$P/d1.log" "$P/d1.json" >&2; fail "10d alloc warm"; }
check_reach_written "$P/d1.json" "10d-alloc-warm"
D_OKEY="$(find "$CAS10D/testbin" -maxdepth 1 -name '*.reach' -exec basename {} .reach \;)"
[ "$(printf '%s\n' "$D_OKEY" | grep -c .)" = "1" ] || fail "10d expected 1 .reach, got: $D_OKEY"
rm -f "$CAS10D/testbin/$D_OKEY.reach"
PION_CACHE_DIR="$CAS10D" PION_CAS_TRACE=1 PION_TEST_REACH_BEFORE_SIDECAR_WRITE_PAUSE="$P/bar3" \
  "$PIONC" test --release --profile=alloc --json --write-reach "$P/d_snap2.json" "$SHARED_P/ws/pa" > "$P/d2.json" 2> "$P/d2.log" &
D2_PID=$!
rp_lock_assert_blocked "$CAS10D" "$P/bar3/ready.fifo" "$P/bar3/release.fifo" "$D2_PID" "^testbin:${D_OKEY}\.reach$" "$CAS10D/testbin" ".reach" "10d" ||
  { wait "$D2_PID" || true; fail "10d lock-serialized rebuild_test publish"; }
wait "$D2_PID" || { cat "$P/d2.log" "$P/d2.json" >&2; fail "10d alloc rebuild"; }
check_reach_written "$P/d2.json" "10d-alloc-rebuild"
expect_line "$P/d2.log" "testmeta=pa REBUILD_REACH" "10d-alloc-rebuild-trace"
reject_line "$P/d2.log" "reach_mismatch" "10d-alloc-no-mismatch"

# --release --profile=rc rebuild parity with real RC operations (Array[Array[Int]]).
mkdir -p "$P/rc_pkg"
wf > "$P/rc_pkg/pion.toml" <<'EOF'
[package]
name = "rc_pkg"
version = "0.1.0"
EOF
wf > "$P/rc_pkg/lib.pion" <<'EOF'
fn nested_rc(n : Int) -> Int {
  let mut outer : Array[Array[Int]] = []
  let mut i = 0
  while i < n {
    outer.push([i, i + 1])
    i = i + 1
  }
  let mut s = 0
  let mut j = 0
  while j < outer.length() {
    s = s + outer[j][0] + outer[j][1]
    j = j + 1
  }
  s
}
test "rc_ok" {
  if nested_rc(4) != 16 { panic("rc") }
}
EOF
CAS10D_RC="$P/cas10d_rc"
mkdir -p "$CAS10D_RC"
PION_CACHE_DIR="$CAS10D_RC" "$PIONC" test --release --profile=rc --json --write-reach "$P/d_rc1.json" "$P/rc_pkg" > "$P/drc1.json" 2> "$P/drc1.log" ||
  { cat "$P/drc1.log" "$P/drc1.json" >&2; fail "10d rc warm"; }
check_reach_written "$P/drc1.json" "10d-rc-warm"
rm -f "$CAS10D_RC/testbin"/*.reach
PION_CACHE_DIR="$CAS10D_RC" PION_CAS_TRACE=1 "$PIONC" test --release --profile=rc --json --write-reach "$P/d_rc2.json" "$P/rc_pkg" > "$P/drc2.json" 2> "$P/drc2.log" ||
  { cat "$P/drc2.log" "$P/drc2.json" >&2; fail "10d rc rebuild"; }
check_reach_written "$P/drc2.json" "10d-rc-rebuild"
expect_line "$P/drc2.log" "testmeta=rc_pkg REBUILD_REACH" "10d-rc-rebuild-trace"
reject_line "$P/drc2.log" "reach_mismatch" "10d-rc-no-mismatch"
rp_assert_no_reach_tmp "$CAS10D_RC/testbin" "10d-rc"

# P0-4 dep package rebuild pin-before-write (drv_reach_rebuild_pkg_no_qbe).
CAS10E="$P/cas10e"
mkdir -p "$CAS10E" "$P/bar4"
mkfifo "$P/bar4/ready.fifo" "$P/bar4/release.fifo"
PION_CACHE_DIR="$CAS10E" "$PIONC" test --release --json --write-reach "$P/e_snap1.json" "$SHARED_S/ws/sapp" > "$P/e1.json" 2> "$P/e1.log" ||
  { cat "$P/e1.log" "$P/e1.json" >&2; fail "10e dep warm"; }
check_reach_written "$P/e1.json" "10e-dep-warm"
E_RKEYS="$(find "$CAS10E/ssa" -maxdepth 1 -name '*.reach' -exec basename {} .reach \; | sort)"
[ -n "$E_RKEYS" ] || fail "10e expected warm ssa/*.reach sidecars"
rm -f "$CAS10E/ssa"/*.reach
PION_CACHE_DIR="$CAS10E" PION_CAS_TRACE=1 PION_TEST_REACH_BEFORE_SIDECAR_WRITE_PAUSE="$P/bar4" \
  "$PIONC" test --release --json --write-reach "$P/e_snap2.json" "$SHARED_S/ws/sapp" > "$P/e2.json" 2> "$P/e2.log" &
E2_PID=$!
E_PIN_RE="^($(printf '%s\n' "$E_RKEYS" | paste -sd'|' -))$"
rp_lock_assert_blocked "$CAS10E" "$P/bar4/ready.fifo" "$P/bar4/release.fifo" "$E2_PID" "$E_PIN_RE" "$CAS10E/ssa" ".reach" "10e" ||
  { wait "$E2_PID" || true; fail "10e lock-serialized rebuild_pkg publish"; }
wait "$E2_PID" || { cat "$P/e2.log" "$P/e2.json" >&2; fail "10e dep rebuild"; }
check_reach_written "$P/e2.json" "10e-dep-rebuild"
expect_line "$P/e2.log" "pkg=sdep REBUILD_REACH" "10e-dep-rebuild-trace"

rp_assert_no_reach_tmp "$CAS10E/ssa" "10e"

# P1 exact diagnostic propagation, short fallback_reason contract, and zero tmp leaks.
rm -f "$CAS10D/testbin"/*.reach
mkdir "$CAS10D/testbin/$D_OKEY.reach"
check_diag_err() {
  _rc="$1"; _file="$2"; _stage="$3"; _okey="$4"; _chk_fb="$5"
  python3 -SI - "$_rc" "$_file" "$_stage" "$_okey" "$_chk_fb" <<'PY'
import json, sys
rc, path, stage, okey, chk_fb = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5] == "1"
d = json.load(open(path))
assert rc == 4, (rc, d)
rs = d.get("reach_snapshot") or {}
err = rs.get("error", "")
assert rs.get("written") is False, d
for needle in ("reach_unavailable", f"stage={stage}", "pkg=pa", f"key={okey[:16]}"):
    assert needle in err, (needle, err, d)
assert "\t" not in err, err
if chk_fb:
    fb = d["selection"]["packages"][0]["fallback_reason"]
    assert fb == "reach_unavailable", (fb, d)
PY
}
set +e
PION_CACHE_DIR="$CAS10D" "$PIONC" test --release --profile=alloc --affected-from "$P/d_snap1.json" --json --write-reach "$P/d_err1.json" "$SHARED_P/ws/pa" > "$P/derr1.json" 2> "$P/derr1.log"
DERR1_RC=$?
set -e
check_diag_err "$DERR1_RC" "$P/derr1.json" "rebuild_test_write" "$D_OKEY" 1
rp_assert_no_reach_tmp "$CAS10D/testbin" "10d-err-rebuild"

rm -f "$CAS10D/testmeta"/*.tsv
set +e
PION_CACHE_DIR="$CAS10D" "$PIONC" test --jobs 2 --release --profile=alloc --json --write-reach "$P/d_err2.json" "$SHARED_P/ws" > "$P/derr2.json" 2> "$P/derr2.log"
DERR2_RC=$?
set -e
check_diag_err "$DERR2_RC" "$P/derr2.json" "test_worker_publish" "$D_OKEY" 0
rp_assert_no_reach_tmp "$CAS10D/testbin" "10d-err-worker"

rm -f "$CAS10D/testmeta"/*.tsv
set +e
PION_CACHE_DIR="$CAS10D" "$PIONC" test --jobs 1 --release --profile=alloc --json --write-reach "$P/d_err3.json" "$SHARED_P/ws/pa" > "$P/derr3.json" 2> "$P/derr3.log"
DERR3_RC=$?
set -e
check_diag_err "$DERR3_RC" "$P/derr3.json" "test_serial_write" "$D_OKEY" 0
rp_assert_no_reach_tmp "$CAS10D/testbin" "10d-err-serial"
rmdir "$CAS10D/testbin/$D_OKEY.reach"
}

tr_group_4() {
P="$TMP_DIR/reach_pin"
mkdir -p "$P"
# 10f: Chunked RC dependency package (sdep rc_loop + closures) under --release --profile=rc
# rebuilds missing ssa/*.reach via drv_reach_rebuild_pkg_no_qbe(no_inline_rc=true) without reach_mismatch.
CAS10F="$P/cas10f"
mkdir -p "$CAS10F"
PION_CACHE_DIR="$CAS10F" "$PIONC" test --release --profile=rc --json --write-reach "$P/f_snap1.json" "$SHARED_S/ws/sapp" > "$P/f1.json" 2> "$P/f1.log" ||
  { cat "$P/f1.log" "$P/f1.json" >&2; fail "10f sdep rc warm"; }
check_reach_written "$P/f1.json" "10f-sdep-rc-warm"
[ -n "$(find "$CAS10F/obj" -maxdepth 1 -name '*.objs' -print 2>/dev/null || true)" ] || fail "10f expected chunked manifest .objs for sdep"
rm -f "$CAS10F/ssa"/*.reach
PION_CACHE_DIR="$CAS10F" PION_CAS_TRACE=1 "$PIONC" test --release --profile=rc --json --write-reach "$P/f_snap2.json" "$SHARED_S/ws/sapp" > "$P/f2.json" 2> "$P/f2.log" ||
  { cat "$P/f2.log" "$P/f2.json" >&2; fail "10f sdep rc rebuild"; }
check_reach_written "$P/f2.json" "10f-sdep-rc-rebuild"
expect_line "$P/f2.log" "pkg=sdep REBUILD_REACH" "10f-sdep-rc-rebuild-trace"
reject_line "$P/f2.log" "reach_mismatch" "10f-sdep-rc-no-mismatch"
rp_assert_no_reach_tmp "$CAS10F/ssa" "10f"

echo "=== [11/11] mixed-unit reach rebuild, mismatch self-heal & grouped testmeta fallback ==="
M="$TMP_DIR/mismatch_heal"
mkdir -p "$M/mix_ws/mdep" "$M/mix_ws/mapp" "$M/gpkg"
printf '[workspace]\nmembers = ["mdep", "mapp"]\n' > "$M/mix_ws/pion.toml"
printf '[package]\nname = "mdep"\nversion = "0.1.0"\n' > "$M/mix_ws/mdep/pion.toml"
printf '[package]\nname = "mapp"\nversion = "0.1.0"\n[dependencies]\nmdep = { path = "../mdep" }\n' > "$M/mix_ws/mapp/pion.toml"
wf > "$M/mix_ws/mapp/main.pion" <<'EOF'
import "mdep"
pub fn main() -> Int { mdep::g0_0(1) + mdep::g1_0(1) - 2 }
test "mix_ok" {
  if mdep::g0_0(1) != 1 { panic("bad-g0") }
  if mdep::g1_0(1) != 1 { panic("bad-g1") }
}
EOF
python3 -SI - "$M/mix_ws/mdep" <<'PY'
from pathlib import Path
import sys

def fnv_cuts(name: str) -> bool:
    h = 14695981039346656037
    for ch in name:
        h = ((h ^ ord(ch)) * 1099511628211) & 0xFFFFFFFFFFFFFFFF
    return ((h >> 32) & 7) == 0

d = Path(sys.argv[1])
# Pick 23 non-cutting files followed by 1 cutting file for group 0, then 24
# non-cutting files for group 1 (48 files total -> exactly 2 file groups).
g0_names, g1_names = [], []
idx = 0
while len(g0_names) < 23:
    nm = f"a_{idx:03d}.pion"
    idx += 1
    if not fnv_cuts(nm):
        g0_names.append(nm)
while len(g0_names) < 24:
    nm = f"a_{idx:03d}.pion"
    idx += 1
    if fnv_cuts(nm):
        g0_names.append(nm)
while len(g1_names) < 24:
    nm = f"b_{idx:03d}.pion"
    idx += 1
    if not fnv_cuts(nm):
        g1_names.append(nm)

def write_group(prefix: str, names: list[str]) -> None:
    for gi, nm in enumerate(names):
        if gi == 0:
            lines = [
                f"pub fn {prefix}_apply(s : String, f : (String) -> Int) -> Int {{ f(s) }}",
                f"fn {prefix}_rc_loop(s : String, n : Int) -> Int {{",
                "  let mut acc = 0",
                "  let mut k = 0",
                "  let g = fn(x : String) -> Int { let xs = [x]; xs.length() }",
                "  while k < n {",
                "    let a = [(s, k)]",
                "    let b = [s, s + k.to_string()]",
                f"    acc = acc + a.length() + b.length() - 2 + g(s) + {prefix}_apply(s, g) - 2",
                "    k = k + 1",
                "  }",
                "  acc",
                "}",
                f"pub fn {prefix}_0(x : Int) -> Int {{",
                "  let mut acc = x",
            ]
        else:
            lines = [f"pub fn {prefix}_{gi}(x : Int) -> Int {{", "  let mut acc = x"]
        for j in range(360):
            lines.append(f"  acc = acc + {1 if j % 2 == 0 else -1}")
        if gi == 0:
            lines.append(f"  acc = acc + {prefix}_rc_loop(\"hi\", 2) - 2")
        lines.extend(["  acc", "}"])
        (d / nm).write_text("\n".join(lines) + "\n")

write_group("g0", g0_names)
write_group("g1", g1_names)
PY

# A1: Mixed manifest with unsliced unit 0 + sliced unit 1 (zero .reach).
M_CAS_SLICE="$M/cas_slice"
M_CAS_UNSLICE="$M/cas_unslice"
M_CAS_MIX="$M/cas_mix"
mkdir -p "$M_CAS_SLICE" "$M_CAS_UNSLICE" "$M_CAS_MIX"
PION_CACHE_DIR="$M_CAS_SLICE" PION_CAS_TRACE=1 "$PIONC" build --release -o "$M/mapp_s" "$M/mix_ws/mapp" > "$M/mb_s.log" 2>&1 ||
  { cat "$M/mb_s.log" >&2; fail "11a1 sliced build"; }
PION_CACHE_DIR="$M_CAS_UNSLICE" PION_CAS_TRACE=1 "$PIONC" build --release --profile=alloc -o "$M/mapp_u" "$M/mix_ws/mapp" > "$M/mb_u.log" 2>&1 ||
  { cat "$M/mb_u.log" >&2; fail "11a1 unsliced build"; }
grep -E '^\[cas\] slices=mdep__[0-9a-f]+\.0 ' "$M/mb_s.log" > /dev/null || { cat "$M/mb_s.log" >&2; fail "11a1-u0-sliced"; }
grep -E '^\[cas\] slices=mdep__[0-9a-f]+\.1 ' "$M/mb_s.log" > /dev/null || { cat "$M/mb_s.log" >&2; fail "11a1-u1-sliced"; }
reject_line "$M/mb_u.log" '\[cas\] slices=mdep__' "11a1-unsliced-build"
cp -R "$M_CAS_SLICE"/. "$M_CAS_MIX"/
rm -f "$M_CAS_MIX/ssa"/*.reach
python3 -SI - "$M_CAS_SLICE" "$M_CAS_UNSLICE" "$M_CAS_MIX" <<'PY'
import hashlib, pathlib, shutil, sys
cs, cu, cm = map(pathlib.Path, sys.argv[1:4])

def parse_man(path: pathlib.Path):
    lines = path.read_text().splitlines()
    hdr = lines[0].split("\t")
    assert hdr[0] == "objs-v2", hdr
    return hdr[1], [ln.split("\t") for ln in lines[1:]]

def classify_chunk(cas: pathlib.Path, ck: str) -> str:
    data = (cas / "obj" / f"{ck}.o").read_bytes()
    has0 = b"g0_0" in data
    has1 = b"g1_0" in data
    if has0 and not has1:
        return "g0"
    if has1 and not has0:
        return "g1"
    return "other"

target_man = None
for p in sorted((cs / "obj").glob("*.objs")):
    uk, rows = parse_man(p)
    tags = {classify_chunk(cs, r[0]) for r in rows}
    if "g0" in tags and "g1" in tags:
        target_man = (p.name, uk, rows)
        break
assert target_man is not None, "no mdep multi-group manifest found"
mname, uk, s_rows = target_man
u_uk, u_rows = parse_man(cu / "obj" / mname)
assert u_uk == uk, (u_uk, uk)

# Replace unit 0 (g0) chunk(s) with unsliced ones while keeping unit 1 (g1) sliced.
u_g0 = [r for r in u_rows if classify_chunk(cu, r[0]) == "g0"]
s_g0 = [r for r in s_rows if classify_chunk(cs, r[0]) == "g0"]
assert u_g0 and s_g0 and [r[0] for r in u_g0] != [r[0] for r in s_g0], (u_g0, s_g0)
for r in u_g0:
    ck = r[0]
    for sub, ext in [("obj", ".o"), ("obj", ".cmeta"), ("obj", ".osha")]:
        src = cu / sub / f"{ck}{ext}"
        if src.exists():
            shutil.copy2(src, cm / sub / f"{ck}{ext}")
out_rows = []
inserted = False
for r in s_rows:
    if classify_chunk(cs, r[0]) == "g0":
        if not inserted:
            out_rows.extend(u_g0)
            inserted = True
    else:
        out_rows.append(r)
body = "".join("\t".join(r) + "\n" for r in out_rows)
csum = hashlib.sha256(f"objs-v2|{uk}|{body}".encode()).hexdigest()
(cm / "obj" / mname).write_text(f"objs-v2\t{uk}\t{csum}\n{body}")
PY
PION_CACHE_DIR="$M_CAS_MIX" PION_CAS_TRACE=1 "$PIONC" test --release --json --write-reach "$M/a1_snap.json" "$M/mix_ws/mapp" > "$M/a1.json" 2> "$M/a1.log" ||
  { cat "$M/a1.log" "$M/a1.json" >&2; fail "11a1 mixed-unit reach rebuild"; }
check_reach_written "$M/a1.json" "11a1-mixed-unit"
expect_line "$M/a1.log" "pkg=mdep REBUILD_REACH" "11a1-rebuild"
expect_line "$M/a1.log" "pkg=mdep REBUILD_REACH_UNIT_UNSLICE unit=0" "11a1-u0-unslice"
reject_line "$M/a1.log" "REBUILD_REACH_FALLBACK" "11a1-no-fallback"
reject_line "$M/a1.log" "reach_mismatch" "11a1-no-mismatch"

# A2: Foreign/reordered valid objs-v2 manifest missing .reach self-heals via fallback.
M_CAS_FB="$M/cas_fb"
mkdir -p "$M_CAS_FB"
PION_CACHE_DIR="$M_CAS_FB" "$PIONC" build --release -o "$M/sapp_fb" "$SHARED_S/ws/sapp" > "$M/fb_b.log" 2>&1 ||
  { cat "$M/fb_b.log" >&2; fail "11a2 build"; }
rm -f "$M_CAS_FB/ssa"/*.reach
python3 -SI - "$M_CAS_FB" <<'PY'
import hashlib, pathlib, sys
cas = pathlib.Path(sys.argv[1])
mans = sorted((cas / "obj").glob("*.objs"))
swapped = 0
for p in mans:
    lines = p.read_text().splitlines()
    hdr = lines[0].split("\t")
    rows = lines[1:]
    if len(rows) >= 2:
        rows[0], rows[1] = rows[1], rows[0]
        body = "\n".join(rows) + "\n"
        csum = hashlib.sha256(f"objs-v2|{hdr[1]}|{body}".encode()).hexdigest()
        p.write_text(f"objs-v2\t{hdr[1]}\t{csum}\n{body}")
        swapped += 1
assert swapped >= 1, "expected multi-chunk .objs manifest for sdep"
PY
PION_CACHE_DIR="$M_CAS_FB" PION_CAS_TRACE=1 "$PIONC" test --release --json --write-reach "$M/a2_snap1.json" "$SHARED_S/ws/sapp" > "$M/a2_1.json" 2> "$M/a2_1.log" ||
  { cat "$M/a2_1.log" "$M/a2_1.json" >&2; fail "11a2 fallback heal"; }
check_reach_written "$M/a2_1.json" "11a2-fallback"
expect_line "$M/a2_1.log" "pkg=sdep REBUILD_REACH_FALLBACK reason=reach_mismatch" "11a2-fallback-trace"
PION_CACHE_DIR="$M_CAS_FB" PION_CAS_TRACE=1 "$PIONC" test --release --json --write-reach "$M/a2_snap2.json" "$SHARED_S/ws/sapp" > "$M/a2_2.json" 2> "$M/a2_2.log" ||
  { cat "$M/a2_2.log" "$M/a2_2.json" >&2; fail "11a2 warm after heal"; }
check_reach_written "$M/a2_2.json" "11a2-warm-healed"
expect_line "$M/a2_2.log" "pkg=sdep HIT" "11a2-healed-hit"
reject_line "$M/a2_2.log" "REBUILD_REACH" "11a2-healed-no-rebuild"

# A3: Real corrupt/unwritable dep .reach stays strictly fail-closed (rc=4).
rm -rf "$M_CAS_FB/reachfp"
A3_KEY="$(find "$M_CAS_FB/ssa" -maxdepth 1 -name '*.reach' -exec basename {} .reach \; | sort | head -1)"
[ -n "$A3_KEY" ] || fail "11a3 missing ssa/*.reach"
cp "$M_CAS_FB/ssa/$A3_KEY.reach" "$M/a3.reach.bak"
printf 'reach-v2\ncorrupt\n' > "$M_CAS_FB/ssa/$A3_KEY.reach"
set +e
PION_CACHE_DIR="$M_CAS_FB" PION_CAS_TRACE=1 "$PIONC" test --release --json --write-reach "$M/a3_c.json" "$SHARED_S/ws/sapp" > "$M/a3_corrupt.json" 2> "$M/a3_corrupt.log"
A3C_RC=$?
set -e
python3 -SI - "$A3C_RC" "$M/a3_corrupt.json" "$A3_KEY" <<'PY'
import json, sys
rc, d, key = int(sys.argv[1]), json.load(open(sys.argv[2])), sys.argv[3]
assert rc == 4, (rc, d)
rs = d.get("reach_snapshot") or {}
err = rs.get("error", "")
assert rs.get("written") is False, d
for needle in ("reach_corrupt", "stage=decode_dep_reach", f"key={key[:16]}"):
    assert needle in err, (needle, err, d)
PY
reject_line "$M/a3_corrupt.log" "REBUILD_REACH_FALLBACK" "11a3-corrupt-no-fallback"
rm -rf "$M_CAS_FB/reachfp"
rm -f "$M_CAS_FB/ssa/$A3_KEY.reach"
mkdir "$M_CAS_FB/ssa/$A3_KEY.reach"
set +e
PION_CACHE_DIR="$M_CAS_FB" PION_CAS_TRACE=1 "$PIONC" test --release --json --write-reach "$M/a3_w.json" "$SHARED_S/ws/sapp" > "$M/a3_write.json" 2> "$M/a3_write.log"
A3W_RC=$?
set -e
python3 -SI - "$A3W_RC" "$M/a3_write.json" "$A3_KEY" <<'PY'
import json, sys
rc, d, key = int(sys.argv[1]), json.load(open(sys.argv[2])), sys.argv[3]
assert rc == 4, (rc, d)
rs = d.get("reach_snapshot") or {}
err = rs.get("error", "")
assert rs.get("written") is False, d
for needle in ("reach_unavailable", "stage=rebuild_pkg_chunk_write", f"key={key[:16]}"):
    assert needle in err, (needle, err, d)
PY
reject_line "$M/a3_write.log" "REBUILD_REACH_FALLBACK" "11a3-unwritable-no-fallback"
rmdir "$M_CAS_FB/ssa/$A3_KEY.reach"
cp "$M/a3.reach.bak" "$M_CAS_FB/ssa/$A3_KEY.reach"

# A4: Single-chunk fallback (PION_KEEP_NATIVE_SSA=1 over a 2-chunk .objs manifest)
# must bind its single emitted object and .reach sidecar to pkg_key so the next
# run with the same flags is a warm HIT instead of repeating REBUILD_REACH_FALLBACK.
mkdir -p "$M/s18_ws/s18dep" "$M/s18_ws/s18app"
printf '[workspace]\nmembers = ["s18dep", "s18app"]\n' > "$M/s18_ws/pion.toml"
printf '[package]\nname = "s18dep"\nversion = "0.1.0"\n' > "$M/s18_ws/s18dep/pion.toml"
printf '[package]\nname = "s18app"\nversion = "0.1.0"\n[dependencies]\ns18dep = { path = "../s18dep" }\n' > "$M/s18_ws/s18app/pion.toml"
python3 -SI - "$M/s18_ws/s18dep" <<'PY'
from pathlib import Path
import sys
d = Path(sys.argv[1])
for i in range(18):
    (d / f"d{i:02d}.pion").write_text(f"pub fn dv{i}(x : Int) -> Int {{ x + {i} }}\n")
PY
wf > "$M/s18_ws/s18app/main.pion" <<'EOF'
import "s18dep"
pub fn main() -> Int { s18dep::dv0(1) + s18dep::dv17(1) - 19 }
test "s18_ok" {
  if s18dep::dv0(1) != 1 { panic("bad-0") }
  if s18dep::dv17(1) != 18 { panic("bad-17") }
}
EOF
M_CAS_SINGLE="$M/cas_single"
mkdir -p "$M_CAS_SINGLE"
PION_CACHE_DIR="$M_CAS_SINGLE" PION_KEEP_NATIVE_SSA=1 "$PIONC" build --release -o "$M/s18_k" "$M/s18_ws/s18app" > "$M/a4_bk.log" 2>&1 ||
  { cat "$M/a4_bk.log" >&2; fail "11a4 keep build"; }
S18_PK="$(python3 -SI - "$M_CAS_SINGLE" <<'PY'
import pathlib, sys
cas = pathlib.Path(sys.argv[1])
found = [p.stem for p in sorted((cas / "obj").glob("*.o")) if b"dv17" in p.read_bytes() and (cas / "ssa" / f"{p.stem}.ssa").is_file()]
assert len(found) == 1, found
print(found[0])
PY
)"
rm -f "$M_CAS_SINGLE/obj/$S18_PK.o" "$M_CAS_SINGLE/obj/$S18_PK.cmeta" "$M_CAS_SINGLE/obj/$S18_PK.osha" "$M_CAS_SINGLE/ssa"/*.reach
PION_CACHE_DIR="$M_CAS_SINGLE" "$PIONC" build --release -o "$M/s18_g" "$M/s18_ws/s18app" > "$M/a4_bg.log" 2>&1 ||
  { cat "$M/a4_bg.log" >&2; fail "11a4 grouped build"; }
[ -s "$M_CAS_SINGLE/obj/$S18_PK.objs" ] || fail "11a4 expected 2-chunk .objs manifest for s18dep"
[ ! -e "$M_CAS_SINGLE/obj/$S18_PK.o" ] || fail "11a4 unexpected obj/<pkg_key>.o before fallback"
PION_CACHE_DIR="$M_CAS_SINGLE" PION_KEEP_NATIVE_SSA=1 PION_CAS_TRACE=1 "$PIONC" test --release --json --write-reach "$M/a4_snap1.json" "$M/s18_ws/s18app" > "$M/a4_1.json" 2> "$M/a4_1.log" ||
  { cat "$M/a4_1.log" "$M/a4_1.json" >&2; fail "11a4 single-chunk fallback"; }
check_reach_written "$M/a4_1.json" "11a4-fallback"
expect_line "$M/a4_1.log" "pkg=s18dep REBUILD_REACH_FALLBACK reason=reach_mismatch" "11a4-fallback-trace"
[ -s "$M_CAS_SINGLE/obj/$S18_PK.o" ] || fail "11a4 missing healed obj/<pkg_key>.o"
[ -s "$M_CAS_SINGLE/ssa/$S18_PK.reach" ] || fail "11a4 missing healed ssa/<pkg_key>.reach"
PION_CACHE_DIR="$M_CAS_SINGLE" PION_KEEP_NATIVE_SSA=1 PION_CAS_TRACE=1 "$PIONC" test --release --json --write-reach "$M/a4_snap2.json" "$M/s18_ws/s18app" > "$M/a4_2.json" 2> "$M/a4_2.log" ||
  { cat "$M/a4_2.log" "$M/a4_2.json" >&2; fail "11a4 warm after single-chunk heal"; }
check_reach_written "$M/a4_2.json" "11a4-warm"
expect_line "$M/a4_2.log" "pkg=s18dep HIT" "11a4-warm-hit"
reject_line "$M/a4_2.log" "REBUILD_REACH" "11a4-warm-no-rebuild"

# B: >16-file package run with --no-test-cache writes |testobj_grp_v1| testmeta
# without chunk .reach sidecars; subsequent --write-reach heals missing .reach
# sidecars in place with ZERO QBE rebuild and testmeta HIT.
wf > "$M/gpkg/pion.toml" <<'EOF'
[package]
name = "gpkg"
version = "0.1.0"
EOF
python3 -SI - "$M/gpkg" <<'PY'
from pathlib import Path
import sys
d = Path(sys.argv[1])
for i in range(18):
    lines = [f"pub fn gv{i}(x : Int) -> Int {{ x + {i} }}"]
    if i in (0, 8, 17):
        lines.append(f'test "gt_{i}" {{ if gv{i}(10) != {10 + i} {{ panic("gt_{i}") }} }}')
    (d / f"g{i:02d}.pion").write_text("\n".join(lines) + "\n")
PY
M_CAS_GRP="$M/cas_grp"
mkdir -p "$M_CAS_GRP"
PION_CACHE_DIR="$M_CAS_GRP" PION_CAS_TRACE=1 "$PIONC" test --release --no-test-cache --json "$M/gpkg" > "$M/b1.json" 2> "$M/b1.log" ||
  { cat "$M/b1.log" "$M/b1.json" >&2; fail "11b grouped --no-test-cache"; }
[ -n "$(find "$M_CAS_GRP/testmeta" -maxdepth 1 -name '*.tsv' -print 2>/dev/null || true)" ] || fail "11b missing testmeta"
[ -n "$(find "$M_CAS_GRP/obj" -maxdepth 1 -name '*.objs' -print 2>/dev/null || true)" ] || fail "11b expected grouped .objs manifest"
[ -z "$(find "$M_CAS_GRP/testbin" -maxdepth 1 -name '*.reach' -print 2>/dev/null || true)" ] || fail "11b unexpected testbin .reach"
check_counts() {
  python3 -SI - "$1" "$2" <<'PY'
import json, sys
doc = json.load(open(sys.argv[1]))
assert doc.get("ok") is True, (sys.argv[2], doc)
assert doc.get("total") == 3 and doc.get("passed") == 3 and doc.get("failed") == 0, (sys.argv[2], doc)
assert doc.get("reach_snapshot") == {"written": True}, (sys.argv[2], doc)
PY
}
PION_CACHE_DIR="$M_CAS_GRP" PION_CAS_TRACE=1 "$PIONC" test --release --json --write-reach "$M/b2_snap.json" "$M/gpkg" > "$M/b2.json" 2> "$M/b2.log" ||
  { cat "$M/b2.log" "$M/b2.json" >&2; fail "11b grouped->write-reach heal"; }
check_counts "$M/b2.json" "11b-heal"
expect_line "$M/b2.log" "testmeta=gpkg HIT" "11b-heal-hit"
expect_line "$M/b2.log" "testmeta=gpkg REBUILD_REACH reason=reach_missing grp=1" "11b-heal-trace"
reject_line "$M/b2.log" "REBUILD_REACH_FALLBACK" "11b-heal-no-fallback"
reject_line "$M/b2.log" "testmeta=gpkg MISS" "11b-heal-no-miss"
PION_CACHE_DIR="$M_CAS_GRP" PION_CAS_TRACE=1 "$PIONC" test --release --json --write-reach "$M/b3_snap.json" "$M/gpkg" > "$M/b3.json" 2> "$M/b3.log" ||
  { cat "$M/b3.log" "$M/b3.json" >&2; fail "11b warm write-reach after heal"; }
check_counts "$M/b3.json" "11b-warm"
expect_line "$M/b3.log" "testmeta=gpkg HIT" "11b-healed-hit"
reject_line "$M/b3.log" "REBUILD_REACH" "11b-healed-no-rebuild"
[ -n "$(find "$M_CAS_GRP/ssa" -maxdepth 1 -name '*.reach' -print 2>/dev/null || true)" ] || fail "11b expected grouped chunk ssa/*.reach"
[ -z "$(find "$M_CAS_GRP/testbin" -maxdepth 1 -name '*.reach' -print 2>/dev/null || true)" ] || fail "11b unexpected testbin .reach after heal"
}

run_groups tr_group_1 tr_group_2 tr_group_3 tr_group_4
echo "testres_cache: all checks passed"
