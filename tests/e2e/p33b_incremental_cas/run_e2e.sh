#!/bin/sh
# P33-B E2E: multi-package incremental CAS for `pionc check` (.pionsig/.pionstub)
# and `pionc build --target wasm32` (per-package .pionsig/.pionstub/.ssa + final .wasm binary).
set -eu

PIONC="${1:-}"
if [ -z "$PIONC" ]; then
  echo "usage: $0 <pionc>" >&2
  exit 1
fi
case "$PIONC" in
  /*) ;;
  *) PIONC="$(pwd)/$PIONC" ;;
esac

ROOT_DIR="$(cd "$(dirname "$0")/../../.." && pwd)"
WASM_RT="$ROOT_DIR/runtime/pion_wasm_rt.mjs"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

export PION_CACHE_DIR="$TMP_DIR/cas"
mkdir -p "$PION_CACHE_DIR"

usable_cpus() {
  if [ -n "${PION_E2E_GROUP_JOBS:-}" ]; then
    echo "$PION_E2E_GROUP_JOBS"
    return
  fi
  if [ -r /sys/fs/cgroup/cpu.max ]; then
    _cg=$(awk 'NR==1 && $1 != "max" && $2 > 0 { q=int($1/$2); if (q<1) q=1; print q }' /sys/fs/cgroup/cpu.max 2>/dev/null || true)
    if [ -n "$_cg" ]; then
      echo "$_cg"
      return
    fi
  fi
  if [ "$(uname -s)" = Darwin ]; then
    /usr/sbin/sysctl -n hw.logicalcpu 2>/dev/null || echo 1
  else
    nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo "${NUMBER_OF_PROCESSORS:-1}"
  fi
}

run_shell_cases() {

# 6-package virtual workspace:
#   diamond: base -> mid_a, mid_b -> ui -> app
#   sibling: extra
WS="$TMP_DIR/ws"
mkdir -p \
  "$WS/packages/base/src" \
  "$WS/packages/mid_a/src" \
  "$WS/packages/mid_b/src" \
  "$WS/packages/ui/src" \
  "$WS/packages/extra/src" \
  "$WS/cmd/app/src"

cat > "$WS/pion.toml" <<'EOF'
[workspace]
members = [
  "packages/*",
  "cmd/*",
]

[workspace.dependencies]
base = { path = "packages/base" }
mid_a = { path = "packages/mid_a" }
mid_b = { path = "packages/mid_b" }
ui = { path = "packages/ui" }
EOF

cat > "$WS/packages/base/pion.toml" <<'EOF'
[package]
name = "base"
version = "0.1.0"
EOF
cat > "$WS/packages/base/src/lib.pion" <<'EOF'
pub fn seed(x : Int) -> Int {
  x * 2
}
EOF

cat > "$WS/packages/mid_a/pion.toml" <<'EOF'
[package]
name = "mid_a"
version = "0.1.0"

[dependencies]
base = { workspace = true }
EOF
cat > "$WS/packages/mid_a/src/lib.pion" <<'EOF'
import "base" as base

fn helper(v : Int) -> Int {
  v + 1
}

pub fn calc_a(x : Int) -> Int {
  helper(base::seed(x))
}
EOF

cat > "$WS/packages/mid_b/pion.toml" <<'EOF'
[package]
name = "mid_b"
version = "0.1.0"

[dependencies]
base = { workspace = true }
EOF
cat > "$WS/packages/mid_b/src/lib.pion" <<'EOF'
import "base" as base

pub fn calc_b(x : Int) -> Int {
  base::seed(x) + 10
}
EOF

cat > "$WS/packages/ui/pion.toml" <<'EOF'
[package]
name = "ui"
version = "0.1.0"

[dependencies]
mid_a = { workspace = true }
mid_b = { workspace = true }
EOF
cat > "$WS/packages/ui/src/lib.pion" <<'EOF'
import "mid_a" as mid_a
import "mid_b" as mid_b

pub fn summary(x : Int) -> Int {
  mid_a::calc_a(x) + mid_b::calc_b(x)
}
EOF

cat > "$WS/packages/extra/pion.toml" <<'EOF'
[package]
name = "extra"
version = "0.1.0"
EOF
cat > "$WS/packages/extra/src/lib.pion" <<'EOF'
pub fn tag() -> String {
  "extra"
}
EOF

cat > "$WS/cmd/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
ui = { workspace = true }
EOF
cat > "$WS/cmd/app/src/main.pion" <<'EOF'
import "ui" as ui

pub fn main(world : World) -> Int {
  io_println(world, "v1=" + ui::summary(5).to_string())
  0
}
EOF

count_lines() {
  # Returns count of lines matching $1 in file $2 (0 if none).
  grep -c "$1" "$2" 2>/dev/null || true
}

# --- 1. Cold `pionc check`: 6 MISS / 0 HIT ---
LOG1="$TMP_DIR/check_cold.err"
OUT1="$(cd "$WS" && PION_TRACE_CAS=1 "$PIONC" check --json 2>"$LOG1")"
printf '%s' "$OUT1" | grep -q '"ok":true' || {
  echo "FAIL: cold check failed: $OUT1" >&2
  cat "$LOG1" >&2
  exit 1
}
MISS1="$(count_lines '^\[cas-check\] pkg=.* MISS ' "$LOG1")"
HIT1="$(count_lines '^\[cas-check\] pkg=.* HIT ' "$LOG1")"
if [ "$MISS1" -ne 6 ] || [ "$HIT1" -ne 0 ]; then
  echo "FAIL: cold check expected 6 MISS / 0 HIT, got MISS=$MISS1 HIT=$HIT1" >&2
  cat "$LOG1" >&2
  exit 1
fi

# --- 2. Warm `pionc check`: 6 HIT / 0 MISS ---
LOG2="$TMP_DIR/check_warm.err"
OUT2="$(cd "$WS" && PION_TRACE_CAS=1 "$PIONC" check --json 2>"$LOG2")"
printf '%s' "$OUT2" | grep -q '"ok":true' || {
  echo "FAIL: warm check failed: $OUT2" >&2
  cat "$LOG2" >&2
  exit 1
}
MISS2="$(count_lines '^\[cas-check\] pkg=.* MISS ' "$LOG2")"
HIT2="$(count_lines '^\[cas-check\] pkg=.* HIT ' "$LOG2")"
if [ "$MISS2" -ne 0 ] || [ "$HIT2" -ne 6 ]; then
  echo "FAIL: warm check expected 0 MISS / 6 HIT, got MISS=$MISS2 HIT=$HIT2" >&2
  cat "$LOG2" >&2
  exit 1
fi

# --- 3. Private body edit in `mid_a` (same pub sig): ONLY `mid_a` MISS, 5 HIT ---
cat > "$WS/packages/mid_a/src/lib.pion" <<'EOF'
import "base" as base

fn helper(v : Int) -> Int {
  v + 2
}

pub fn calc_a(x : Int) -> Int {
  helper(base::seed(x))
}
EOF
LOG3="$TMP_DIR/check_body.err"
OUT3="$(cd "$WS" && PION_TRACE_CAS=1 "$PIONC" check --json 2>"$LOG3")"
printf '%s' "$OUT3" | grep -q '"ok":true' || {
  echo "FAIL: body-edit check failed: $OUT3" >&2
  cat "$LOG3" >&2
  exit 1
}
MISS3="$(count_lines '^\[cas-check\] pkg=.* MISS ' "$LOG3")"
HIT3="$(count_lines '^\[cas-check\] pkg=.* HIT ' "$LOG3")"
if [ "$MISS3" -ne 1 ] || [ "$HIT3" -ne 5 ] || ! grep -q '^\[cas-check\] pkg=mid_a MISS ' "$LOG3"; then
  echo "FAIL: body-edit check expected ONLY mid_a MISS (1 MISS / 5 HIT), got MISS=$MISS3 HIT=$HIT3" >&2
  cat "$LOG3" >&2
  exit 1
fi

# --- 4. Breaking pub signature in `mid_a`: error reported & NEVER cached ---
cat > "$WS/packages/mid_a/src/lib.pion" <<'EOF'
import "base" as base

pub fn calc_a(x : String) -> Int {
  base::seed(x.length())
}
EOF
set +e
ERR4A="$(cd "$WS" && PION_TRACE_CAS=1 "$PIONC" check --json 2>"$TMP_DIR/err4a.err")"
RC4A=$?
ERR4B="$(cd "$WS" && PION_TRACE_CAS=1 "$PIONC" check --json 2>"$TMP_DIR/err4b.err")"
RC4B=$?
set -e
if [ "$RC4A" -eq 0 ] || ! printf '%s' "$ERR4A" | grep -q 'E_TYPE_MISMATCH'; then
  echo "FAIL: breaking pub sig first check must fail with E_TYPE_MISMATCH (rc=$RC4A): $ERR4A" >&2
  exit 1
fi
if [ "$RC4B" -eq 0 ] || ! printf '%s' "$ERR4B" | grep -q 'E_TYPE_MISMATCH'; then
  echo "FAIL: breaking pub sig repeated check must still fail (never cached) (rc=$RC4B): $ERR4B" >&2
  exit 1
fi

# Restore `mid_a` and verify check turns green again.
cat > "$WS/packages/mid_a/src/lib.pion" <<'EOF'
import "base" as base

fn helper(v : Int) -> Int {
  v + 2
}

pub fn calc_a(x : Int) -> Int {
  helper(base::seed(x))
}
EOF
OUT4C="$(cd "$WS" && PION_TRACE_CAS=1 "$PIONC" check --json 2>"$TMP_DIR/err4c.err")"
printf '%s' "$OUT4C" | grep -q '"ok":true' || {
  echo "FAIL: restored check failed: $OUT4C" >&2
  exit 1
}

# --- 5. Multi-package `pionc build --release --target wasm32` CAS ---
WASM_OUT="$TMP_DIR/app.wasm"

# 5a. Cold wasm32 build: all 5 packages in `app` closure MISS + binary MISS
WLOG1="$TMP_DIR/wasm_cold.err"
(cd "$WS" && PION_TRACE_CAS=1 "$PIONC" build --release --target wasm32 -p app -o "$WASM_OUT" 2>"$WLOG1")
WMISS1="$(count_lines '^\[cas-wasm\] pkg=.* MISS ' "$WLOG1")"
WHIT1="$(count_lines '^\[cas-wasm\] pkg=.* HIT ' "$WLOG1")"
if [ "$WMISS1" -ne 5 ] || [ "$WHIT1" -ne 0 ] || ! grep -q '^\[cas-wasm-bin\] MISS ' "$WLOG1"; then
  echo "FAIL: cold wasm32 expected 5 MISS / 0 HIT + bin MISS, got MISS=$WMISS1 HIT=$WHIT1" >&2
  cat "$WLOG1" >&2
  exit 1
fi
WRUN1="$(node "$WASM_RT" "$WASM_OUT")"
# seed(5)=10; calc_a(5)=10+2=12; calc_b(5)=10+10=20; summary(5)=32
if [ "$WRUN1" != "v1=32" ]; then
  echo "FAIL: cold wasm32 run output mismatch: expected 'v1=32', got '$WRUN1'" >&2
  exit 1
fi

# 5b. Warm wasm32 rebuild: all 5 pkg HIT + [cas-wasm-bin] HIT
WLOG2="$TMP_DIR/wasm_warm.err"
(cd "$WS" && PION_TRACE_CAS=1 "$PIONC" build --release --target wasm32 -p app -o "$WASM_OUT" 2>"$WLOG2")
WMISS2="$(count_lines '^\[cas-wasm\] pkg=.* MISS ' "$WLOG2")"
WHIT2="$(count_lines '^\[cas-wasm\] pkg=.* HIT ' "$WLOG2")"
if [ "$WMISS2" -ne 0 ] || [ "$WHIT2" -ne 5 ] || ! grep -q '^\[cas-wasm-bin\] HIT ' "$WLOG2"; then
  echo "FAIL: warm wasm32 expected 0 MISS / 5 HIT + bin HIT, got MISS=$WMISS2 HIT=$WHIT2" >&2
  cat "$WLOG2" >&2
  exit 1
fi
WRUN2="$(node "$WASM_RT" "$WASM_OUT")"
if [ "$WRUN2" != "v1=32" ]; then
  echo "FAIL: warm wasm32 run output mismatch: expected 'v1=32', got '$WRUN2'" >&2
  exit 1
fi

# 5c. Edit ONLY `app`: base/mid_a/mid_b/ui ALL [cas-wasm] HIT, ONLY app MISS, updated output in Node
cat > "$WS/cmd/app/src/main.pion" <<'EOF'
import "ui" as ui

pub fn main(world : World) -> Int {
  io_println(world, "v2=" + (ui::summary(5) + 100).to_string())
  0
}
EOF
WLOG3="$TMP_DIR/wasm_incr.err"
(cd "$WS" && PION_TRACE_CAS=1 "$PIONC" build --release --target wasm32 -p app -o "$WASM_OUT" 2>"$WLOG3")
WMISS3="$(count_lines '^\[cas-wasm\] pkg=.* MISS ' "$WLOG3")"
WHIT3="$(count_lines '^\[cas-wasm\] pkg=.* HIT ' "$WLOG3")"
if [ "$WMISS3" -ne 1 ] || [ "$WHIT3" -ne 4 ] || ! grep -q '^\[cas-wasm\] pkg=app MISS ' "$WLOG3"; then
  echo "FAIL: incr wasm32 expected ONLY app MISS (1 MISS / 4 HIT), got MISS=$WMISS3 HIT=$WHIT3" >&2
  cat "$WLOG3" >&2
  exit 1
fi
for UP in base mid_a mid_b ui; do
  grep -q "^\[cas-wasm\] pkg=${UP} HIT " "$WLOG3" || {
    echo "FAIL: expected upstream ${UP} to [cas-wasm] HIT" >&2
    cat "$WLOG3" >&2
    exit 1
  }
done
WRUN3="$(node "$WASM_RT" "$WASM_OUT")"
if [ "$WRUN3" != "v2=132" ]; then
  echo "FAIL: incr wasm32 run output mismatch: expected 'v2=132', got '$WRUN3'" >&2
  exit 1
fi

# --- 6. Single-package multi-file incremental unit CAS soundness (P34-B) ---
# Verifies: (a) cold --release multi-file build works, (b) editing ONLY b.pion
# (while a.pion is loaded as a `{ panic() }` .stub) never inlines panic stubs,
# and (c) editing ONLY a.pion's private body & const value (same .sig) updates
# output immediately with zero stale cross-file inline or const folding.
SPKG="$TMP_DIR/single_pkg_units"
mkdir -p "$SPKG"
cat > "$SPKG/a.pion" <<'EOF'
let K : Int = 7

fn tiny_add(x : Int) -> Int {
  x + 10
}
EOF
cat > "$SPKG/b.pion" <<'EOF'
fn run(x : Int) -> Int {
  tiny_add(x) + K
}
EOF
cat > "$SPKG/main.pion" <<'EOF'
pub fn main(world : World) -> Int {
  io_println(world, "u=" + run(5).to_string())
  0
}
EOF

UBIN="$TMP_DIR/unit_app"
# 6a. Cold --release build
"$PIONC" build --release -o "$UBIN" "$SPKG"
UOUT1="$("$UBIN")"
if [ "$UOUT1" != "u=22" ]; then
  echo "FAIL: P34-B cold multi-file unit build expected 'u=22', got '$UOUT1'" >&2
  exit 1
fi

# 6b. Edit ONLY b.pion -> a.pion is parsed from `{ panic() }` stub; must NOT panic
cat > "$SPKG/b.pion" <<'EOF'
fn run(x : Int) -> Int {
  tiny_add(x) + K + 5
}
EOF
"$PIONC" build --release -o "$UBIN" "$SPKG"
UOUT2="$("$UBIN")"
if [ "$UOUT2" != "u=27" ]; then
  echo "FAIL: P34-B incremental edit of b.pion expected 'u=27', got '$UOUT2'" >&2
  exit 1
fi

# 6c. Edit ONLY a.pion body & const value (identical .sig) -> b.o CAS hit must see new values
cat > "$SPKG/a.pion" <<'EOF'
let K : Int = 13

fn tiny_add(x : Int) -> Int {
  x + 100
}
EOF
"$PIONC" build --release -o "$UBIN" "$SPKG"
UOUT3="$("$UBIN")"
if [ "$UOUT3" != "u=123" ]; then
  echo "FAIL: P34-B incremental edit of a.pion body/const expected 'u=123', got '$UOUT3'" >&2
  exit 1
fi

# --- 7. Linker dead-code & dead-data section GC (P35-B) ---
# Large unreferenced function + 64 KB dead string literal in a dependency package
# must be stripped by `-Wl,--gc-sections` (Linux ELF64 per-fn/per-data sections)
# and `-dead_strip` / `-Wl,-dead_strip` (macOS Mach-O).
GC_WS="$TMP_DIR/gc_ws"
mkdir -p "$GC_WS/deadlib/src" "$GC_WS/deadapp/src"
cat > "$GC_WS/deadlib/pion.toml" <<'EOF'
[package]
name = "deadlib"
version = "0.1.0"
EOF
python3 -S - "$GC_WS/deadlib/src/lib.pion" <<'PYEOF'
import sys
payload = "DEAD_SENTINEL_P35B_" + ("Z" * 65536)
with open(sys.argv[1], "w") as f:
    f.write('pub fn live_calc(x : Int) -> Int {\n  x * 3 + 1\n}\n\n')
    f.write('pub fn dead_heavy_fn(x : Int) -> Int {\n')
    f.write(f'  let big = "{payload}"\n')
    f.write('  big.length() + x\n')
    f.write('}\n')
PYEOF
cat > "$GC_WS/deadapp/pion.toml" <<'EOF'
[package]
name = "deadapp"
version = "0.1.0"

[dependencies]
deadlib = { path = "../deadlib" }
EOF
cat > "$GC_WS/deadapp/src/main.pion" <<'EOF'
import "deadlib" as deadlib

pub fn main(world : World) -> Int {
  io_println(world, "gc=" + deadlib::live_calc(14).to_string())
  0
}
EOF

GC_BIN="$TMP_DIR/gc_app"
"$PIONC" build --release -o "$GC_BIN" "$GC_WS/deadapp"
GC_OUT="$("$GC_BIN")"
if [ "$GC_OUT" != "gc=43" ]; then
  echo "FAIL: P35-B gc_app output mismatch: expected 'gc=43', got '$GC_OUT'" >&2
  exit 1
fi
if grep -a -q "DEAD_SENTINEL_P35B_" "$GC_BIN"; then
  echo "FAIL: P35-B dead 64 KB string literal was NOT stripped from $GC_BIN" >&2
  exit 1
fi
if command -v nm >/dev/null 2>&1 && nm "$GC_BIN" 2>/dev/null | grep -q "dead_heavy_fn"; then
  echo "FAIL: P35-B dead_heavy_fn symbol was NOT stripped from $GC_BIN" >&2
  exit 1
fi
GC_SIZE="$(wc -c < "$GC_BIN" | tr -d ' ')"
printf '%s\n' "$GC_SIZE" > "$TMP_DIR/gc_size"
if [ "$GC_SIZE" -ge 131072 ]; then
  echo "FAIL: P35-B gc_app size too large (${GC_SIZE} B >= 131072 B)" >&2
  exit 1
fi

}

# A successful downstream check must not survive a new private declaration
# which would win name lookup. Each independent sub-suite runs in its own
# directory and CAS inside a bounded ThreadPoolExecutor (respecting cgroup
# cpu.max and PION_E2E_GROUP_JOBS); outputs print in the original order.
run_py_cases() {
python3 -S - "$PIONC" "$TMP_DIR" <<'PY'
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import subprocess
import sys

pionc, tmp = sys.argv[1:]

def usable_cpus():
    if os.environ.get("PION_E2E_GROUP_JOBS"):
        try:
            return max(1, int(os.environ["PION_E2E_GROUP_JOBS"]))
        except ValueError:
            pass
    n = os.cpu_count() or 1
    if hasattr(os, "sched_getaffinity"):
        try:
            n = min(n, len(os.sched_getaffinity(0)))
        except OSError:
            pass
    try:
        with open("/sys/fs/cgroup/cpu.max", "r") as f:
            parts = f.readline().split()
            if len(parts) == 2 and parts[0] != "max":
                quota, period = int(parts[0]), int(parts[1])
                if period > 0:
                    n = min(n, max(1, quota // period))
    except (OSError, ValueError):
        pass
    return max(1, n)

def make_lookup_root(tag):
    root = Path(tmp) / f"lookup_{tag}"
    for pkg in ("dep", "client"):
        (root / pkg / "src").mkdir(parents=True)
        manifest = f'[package]\nname = "{pkg}"\nversion = "0.1.0"\n'
        if pkg == "client":
            manifest += '[dependencies]\ndep = { path = "../dep" }\n'
        (root / pkg / "pion.toml").write_text(manifest)
    (root / "pion.toml").write_text('[workspace]\nmembers = ["dep", "client"]\n')
    return root, root / "dep/src/lib.pion", root / "client/src/main.pion"

def run_cmd(ws, cache, args, expect_rc, needle="", not_needle=""):
    env = dict(os.environ, PION_CACHE_DIR=str(cache), PION_CAS_TRACE="1")
    res = subprocess.run([pionc, *args], cwd=ws, env=env, text=True,
                         stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    if expect_rc == 0:
        assert res.returncode == 0, f"expected ok for {args}:\n{res.stdout}"
    else:
        assert res.returncode != 0, f"expected failure for {args}:\n{res.stdout}"
    if needle:
        assert needle in res.stdout, f"missing {needle!r} for {args}:\n{res.stdout}"
    if not_needle:
        assert not_needle not in res.stdout, f"unexpected {not_needle!r} for {args}:\n{res.stdout}"
    return res.stdout

base = """pub struct Thing { priv tag : Int }
pub enum Choice { Pick(Int) }
pub trait Score { fn score(self : Self) -> Int }
impl Score for Thing { fn score(self : Thing) -> Int { 3 } }
fn small(x : Int) -> Int { x + 7 }
pub fn wrapped(x : Int) -> Option[Int] { Some(small(x)) }
"""
app = """import "dep" as d
pub fn choose() -> d::Choice { d::Pick(1) }
pub fn points(r : d::Thing) -> Int { r.score() }
pub fn main(w : World) -> Int { 0 }
test "client" { debug_assert(true, "ok") }
"""
private = """let hidden_a : Int = 1
let hidden_b : Int = 2
fn helper(x : Int) -> Int { x + 1 }
fn log_it(w : World) -> Unit { io_println(w, "hit") }
#thread_local
let hidden_tls : Int = 3
"""
runtime = """fn seed() -> Int { let a : Array[Int] = []; a.push(8); a[0] }
let runtime_value : Int = seed()
"""
collisions = [
    ("pub fn foo(x : Int) -> Int { x }", "pub fn value() -> (Int) -> Int { d::foo }",
     "let foo : Int = 1"),
    ("pub let cb : (Int) -> Int = fn(x : Int) -> Int { x + 1 }",
     "pub fn call_cb() -> Int { d::cb(1) }", "fn cb(x : Int) -> Int { x }"),
    ("", "", 'extern "C" fn Pick(x : Int) -> Int'),
]

def task_priv_lookup(cmd):
    root, dep, client = make_lookup_root(f"priv_{cmd}")
    def run(command, cache, source, expected, extra=""):
        dep.write_text(source)
        client.write_text(app + extra)
        args = ["--workspace", root]
        if command == "build":
            args = ["-o", root / "program", root / "client"]
        env = dict(os.environ, PION_CACHE_DIR=str(root / cache), PION_CAS_TRACE="1")
        result = subprocess.run([pionc, command, *args], env=env, text=True,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        log = result.stdout
        if expected == "E_PRIVATE_SYMBOL":
            assert result.returncode != 0 and expected in log and "E_UNKNOWN_IDENT" not in log, log
        else:
            tag = {"test": "[cas] testmeta", "build": "[cas] pkg", "check": "[cas-check] pkg"}[command]
            assert result.returncode == 0 and f"{tag}=client {expected} " in log, log
    run(cmd, cmd, base, "MISS")
    run(cmd, cmd, base + private, "HIT")
    run(cmd, cmd, base, "HIT")
    run(cmd, cmd + "-delete", base + private, "MISS")
    run(cmd, cmd + "-delete", base, "HIT")
    for edit in (base.replace("tag : Int", "tag : Int64"), base + "pub fn added() -> Int { 1 }\n"):
        run(cmd, cmd, edit, "MISS")
    for edit in (base.replace("x + 7", "x + 8"), base + runtime):
        run(cmd, cmd, edit, "HIT" if cmd == "check" else "MISS")
    for expr in ("d::helper(1)", "d::hidden_a"):
        run(cmd, cmd, base + private, "E_PRIVATE_SYMBOL", f"pub fn misuse() -> Int {{ {expr} }}\n")
    for i, edit in enumerate(("fn Pick(x : Int) -> Int { x }", "let Pick : Int = 1",
                              "fn Thing::score(self : Thing) -> Int { 9 }")):
        cold = f"{cmd}-shadow-{i}"
        run(cmd, cmd, base + edit + "\n", "E_PRIVATE_SYMBOL")
        run(cmd, cold, base + edit + "\n", "E_PRIVATE_SYMBOL")
        run(cmd, cold, base, "MISS")
        run(cmd, cmd, base, "HIT")
    for i, (decl, use, shadow) in enumerate(collisions):
        cache = f"{cmd}-collision-{i}"
        src = base + decl + "\n"
        changed = src + shadow + "\n"
        run(cmd, cache, src, "MISS", use)
        run(cmd, cache, changed, "E_PRIVATE_SYMBOL", use)
        run(cmd, cache + "-cold", changed, "E_PRIVATE_SYMBOL", use)
        run(cmd, cache + "-cold", src, "MISS", use)
        run(cmd, cache, src, "HIT", use)
    return f"private lookup: {cmd} passed"

gbase = """pub struct Thing { priv tag : Int }
pub enum Choice { Pick(Int) }
pub trait Score { fn score(self : Self) -> Int }
impl Score for Thing { fn score(self : Thing) -> Int { 3 } }
pub fn id[T](x : T) -> T { x }
pub fn pad1() -> Int { 1 }
pub fn pad2() -> Int { 2 }
pub fn pad3() -> Int { 3 }
pub fn pad4() -> Int { 4 }
fn reach_h[T](x : T) -> (T, Int) { (x, 10) }
pub fn wrap_reach[T](x : T) -> (T, Int) { reach_h(x) }
"""
gapp = """import "dep" as d
pub fn choose() -> d::Choice { d::Pick(1) }
pub fn points(r : d::Thing) -> Int { r.score() }
pub fn keep() -> Int { d::wrap_reach(d::id(5)).1 }
pub fn main(w : World) -> Int { io_println(w, "g=" + keep().to_string()); 0 }
test "client" { debug_assert(keep() > 0, "ok") }
"""
gpriv1 = """fn unused_a(x : Int) -> Int { x + 1 }
unsafe fn unused_raw() -> Unit { () }
let unused_k : Int = 7
#thread_local
let unused_tls : Int = 9
"""
gpriv2 = """fn unused_a_renamed(x : Int) -> Int { x + 1 }
fn unused_added(x : Int) -> Int { x + 2 }
unsafe fn unused_raw_renamed() -> Unit { () }
let unused_k_renamed : Int = 7
#thread_local
let unused_tls_renamed : Int = 9
"""

def task_gen_lookup(cmd):
    root, dep, client = make_lookup_root(f"gen_{cmd}")
    def grun(command, cache, source, expected, extra=""):
        dep.write_text(source)
        client.write_text(gapp + extra)
        args = ["--workspace", root]
        if command == "build":
            args = ["-o", root / "gprogram", root / "client"]
        env = dict(os.environ, PION_CACHE_DIR=str(root / cache), PION_CAS_TRACE="1")
        result = subprocess.run([pionc, command, *args], env=env, text=True,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        log = result.stdout
        if expected == "E_PRIVATE_SYMBOL":
            assert result.returncode != 0 and expected in log and "E_UNKNOWN_IDENT" not in log, log
        else:
            tag = {"test": "[cas] testmeta", "build": "[cas] pkg", "check": "[cas-check] pkg"}[command]
            assert result.returncode == 0 and f"{tag}=client {expected} " in log, log
    cache = f"gen-{cmd}"
    grun(cmd, cache, gbase, "MISS")
    grun(cmd, cache, gbase + gpriv1, "HIT")
    if cmd == "build":
        stubs = [p.read_text() for p in (root / cache / "sig").glob("*.pionstub")]
        assert any("// @pion-hidden f:unused_a u:unused_raw l:unused_k t:unused_tls\n" in s and "// @pion-names " not in s for s in stubs), stubs
    grun(cmd, cache, gbase + gpriv2, "HIT")
    grun(cmd, cache, gbase, "HIT")
    grun(cmd, cache + "-delete", gbase + gpriv1, "MISS")
    grun(cmd, cache + "-delete", gbase, "HIT")
    for expr in ("d::unused_a(1)", "d::unused_k"):
        grun(cmd, cache, gbase + gpriv1, "E_PRIVATE_SYMBOL", f"pub fn misuse() -> Int {{ {expr} }}\n")
    if cmd == "build":
        out_old = subprocess.check_output([root / "gprogram"], text=True).strip()
        assert out_old == "g=10", out_old
    grun(cmd, cache, gbase.replace("fn reach_h[T](x : T) -> (T, Int) { (x, 10) }", "fn reach_h[T](x : T) -> (T, Int) { (x, 20) }"),
         "HIT" if cmd == "check" else "MISS")
    if cmd == "build":
        out_new = subprocess.check_output([root / "gprogram"], text=True).strip()
        assert out_new == "g=20", out_new
    for i, edit in enumerate(("fn Pick(x : Int) -> Int { x }", "let Pick : Int = 1",
                              "fn Thing::score(self : Thing) -> Int { 9 }",
                              "fn Thing() -> Int { 1 }", "fn min(a : Int, b : Int) -> Int { a }")):
        cold = f"gen-{cmd}-shadow-{i}"
        if edit.startswith("fn Thing()") or edit.startswith("fn min("):
            grun(cmd, cold, gbase, "MISS")
            grun(cmd, cold, gbase + edit + "\n", "MISS")
        else:
            grun(cmd, cache, gbase + edit + "\n", "E_PRIVATE_SYMBOL")
            grun(cmd, cold, gbase + edit + "\n", "E_PRIVATE_SYMBOL")
            grun(cmd, cold, gbase, "MISS")
            grun(cmd, cache, gbase, "HIT")
    return f"generic exports private lookup: {cmd} passed"

dep_common = """pub fn pad1() -> Int { 1 }
pub fn pad2() -> Int { 2 }
pub fn pad3() -> Int { 3 }
pub fn pad4() -> Int { 4 }
"""
dep_generic = dep_common + "pub fn id[T](x : T) -> T { x }\n"
absent_client = """import "dep" as L1
import "dep" as L2
import "dep" as Int
import "dep" as L4
import "dep" as L5
pub struct L1 { n : Int }
pub fn L1::m_inh() -> Int { 7 }
pub trait L2 { fn m_trt(self : Self) -> Int }
impl L2 for Int { fn m_trt(self : Int) -> Int { self + 6 } }
pub trait MyTrait { fn m_bi() -> Int }
impl MyTrait for Int { fn m_bi() -> Int { 7 } }
pub struct L4 { n : Int }
pub fn L4::m_fv() -> Int { 7 }
pub enum L5 { MVar; Other }
pub fn sample_pat(v : L5) -> Int { match v { L5::MVar => 7; _ => 0 } }
pub fn sample() -> Int {
  let f : () -> Int = L4::m_fv
  L1::m_inh() + L2::m_trt(1) + Int::m_bi() + f() + sample_pat(L5::MVar) + L1::pad1()
}
pub fn main(w : World) -> Int { io_println(w, sample().to_string()); 0 }
test "client" { debug_assert(sample() == 36, "ok") }
"""
absent_test_src = """import "dep" as LT
pub struct LT { n : Int }
pub fn LT::m_test() -> Int { 7 }
test "test_only" { debug_assert(LT::m_test() == 7, "ok") }
"""
absent_edits = [
    ("inh_fn", "fn m_inh() -> Int { 1 }", "E_PRIVATE_SYMBOL", ("check", "check-tests", "build", "test")),
    ("inh_let", "let m_inh : Int = 1", "E_PRIVATE_SYMBOL", ("check", "build")),
    ("inh_ext", 'extern "C" fn m_inh() -> Int', "E_PRIVATE_SYMBOL", ("check", "build")),
    ("trt_fn", "fn m_trt() -> Int { 1 }", "E_PRIVATE_SYMBOL", ("check", "check-tests", "build", "test")),
    ("bi_let", "let m_bi : Int = 1", "E_PRIVATE_SYMBOL", ("check", "check-tests", "build", "test")),
    ("fv_fn", "fn m_fv() -> Int { 1 }", "E_PRIVATE_SYMBOL", ("check", "check-tests", "build", "test")),
    ("enum_var", "enum PrivE { MVar }", "E_TYPE_MISMATCH", ("check", "check-tests", "build", "test")),
    ("enum_let", "let MVar : Int = 1", "HIT_OK", ("check",)),
    ("test_fn", "fn m_test() -> Int { 1 }", "E_PRIVATE_SYMBOL", ("check-tests", "test")),
    ("test_let", "let m_test : Int = 1", "E_PRIVATE_SYMBOL", ("check-tests", "test")),
]

def task_absent(exp_label, dbase):
    root, dep, client = make_lookup_root(f"abs_{exp_label}")
    client_test = root / "client/src/main_test.pion"
    def arun(command, cache, dsrc, expected, test_only=False):
        dep.write_text(dsrc)
        client.write_text(absent_client)
        client_test.write_text(absent_test_src)
        if command == "check-tests":
            args = ["check", "--include-tests", "--workspace", root]
        elif command == "build":
            args = ["build", "-o", root / "aprogram", root / "client"]
        else:
            args = [command, "--workspace", root]
        env = dict(os.environ, PION_CACHE_DIR=str(root / cache), PION_CAS_TRACE="1")
        result = subprocess.run([pionc, *args], env=env, text=True,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        log = result.stdout
        if expected in ("E_PRIVATE_SYMBOL", "E_TYPE_MISMATCH"):
            assert result.returncode != 0 and expected in log and "E_UNKNOWN_IDENT" not in log, log
        elif expected == "HIT_OK":
            tag = "[cas-check] pkg" if command == "check" else "[cas-check] tests pkg"
            assert result.returncode == 0 and f"{tag}=client HIT " in log, log
        elif expected == "MISS_OK":
            tag = "[cas-check] pkg" if command == "check" else "[cas-check] tests pkg"
            assert result.returncode == 0 and f"{tag}=client MISS " in log, log
        else:
            if command == "check-tests":
                tag = "[cas-check] tests pkg" if test_only else "[cas-check] pkg"
            else:
                tag = {"test": "[cas] testmeta", "build": "[cas] pkg", "check": "[cas-check] pkg"}[command]
            assert result.returncode == 0 and f"{tag}=client {expected} " in log, log
    for cmd in ("check", "check-tests", "build", "test"):
        cache = f"abs-{exp_label}-{cmd}"
        t_only = cmd == "check-tests"
        arun(cmd, cache, dbase, "MISS", t_only)
        arun(cmd, cache, dbase + "fn unrelated() -> Int { 42 }\n", "HIT", t_only)
    for ename, edit, diag, cmds in absent_edits:
        for cmd in cmds:
            cache = f"abs-{exp_label}-{cmd}"
            t_only = ename.startswith("test_")
            arun(cmd, cache, dbase + edit + "\n", diag, t_only)
            if cmd == cmds[0]:
                arun(cmd, f"{cache}-c-{ename}", dbase + edit + "\n",
                     "MISS" if diag in ("MISS_OK", "HIT_OK") else diag, t_only)
    for cmd in ("check", "check-tests", "build", "test"):
        arun(cmd, f"abs-{exp_label}-{cmd}", dbase, "HIT", cmd == "check-tests")
    if client_test.exists():
        client_test.unlink()
    return f"absent dep ({exp_label}): passed"

def task_sel17():
    # 1. >=17-file package selective check (.asks) must not skip @pion-absent checks
    #    or drop markers on unrelated whitespace edits (both --jobs 1 and --jobs 4),
    #    and adding an absent dep to a previously clean 17-file package must recheck.
    sel17 = Path(tmp) / "sel17"
    for pkg in ("dep", "client"):
        (sel17 / pkg / "src").mkdir(parents=True)
        man = f'[package]\nname = "{pkg}"\nversion = "0.1.0"\n'
        if pkg == "client":
            man += '[dependencies]\ndep = { path = "../dep" }\n'
        (sel17 / pkg / "pion.toml").write_text(man)
    (sel17 / "pion.toml").write_text('[workspace]\nmembers = ["dep", "client"]\n')
    s17_dep = sel17 / "dep/src/lib.pion"
    s17_base = dep_common + "pub fn ok() -> Int { 1 }\n"
    s17_dep.write_text(s17_base)
    (sel17 / "client/src/a.pion").write_text('import "dep" as Local\npub fn use_ok() -> Int { Local::ok() }\n')
    for i in range(15):
        (sel17 / f"client/src/f{i:02d}.pion").write_text(f"pub fn f{i:02d}() -> Int {{ {i} }}\n")
    s17_main = sel17 / "client/src/main.pion"
    s17_main_abs = """pub struct Local { n : Int }
    pub fn Local::get_score() -> Int { 7 }
    pub fn main(w : World) -> Int { io_println(w, (Local::get_score() + use_ok() + f00()).to_string()); 0 }
    """
    for j in (1, 4):
        c = sel17 / f"cas-j{j}"
        s17_dep.write_text(s17_base)
        s17_main.write_text(s17_main_abs)
        (sel17 / "client/src/f00.pion").write_text("pub fn f00() -> Int { 0 }\n")
        run_cmd(sel17, c, ["build", "--jobs", str(j), "-o", sel17 / f"b{j}", sel17 / "client"], 0, "[cas] pkg=client MISS ")
        (sel17 / "client/src/f00.pion").write_text("pub fn f00() -> Int { 0 }  \n")
        run_cmd(sel17, c, ["build", "--jobs", str(j), "-o", sel17 / f"b{j}", sel17 / "client"], 0, "[cas] pkg=client MISS ")
        s17_dep.write_text(s17_base + "fn get_score() -> Int { 1 }\n")
        run_cmd(sel17, c, ["build", "--jobs", str(j), "-o", sel17 / f"b{j}", sel17 / "client"], 1, "E_PRIVATE_SYMBOL", "E_UNKNOWN_IDENT")
        run_cmd(sel17, sel17 / f"cas-j{j}-cold", ["build", "--jobs", str(j), "-o", sel17 / f"bc{j}", sel17 / "client"], 1, "E_PRIVATE_SYMBOL", "E_UNKNOWN_IDENT")
    # Transition clean 17-file package (with .asks) -> introduces absent dep -> collide.
    c_tr = sel17 / "cas-trans"
    s17_dep.write_text(s17_base)
    (sel17 / "client/src/a.pion").write_text('import "dep" as d\nimport "dep" as Local\npub fn use_ok() -> Int { d::ok() }\n')
    s17_main.write_text("pub enum Local { Foo; Bar }\npub fn m(v : Local) -> Int { match v { _ => 7 } }\npub fn main(w : World) -> Int { io_println(w, (m(Local::Bar) + use_ok() + f00()).to_string()); 0 }\n")
    (sel17 / "client/src/f00.pion").write_text("pub fn f00() -> Int { 0 }\n")
    run_cmd(sel17, c_tr, ["build", "--jobs", "1", "-o", sel17 / "bt", sel17 / "client"], 0, "[cas] pkg=client MISS ")
    s17_main.write_text("pub enum Local { Foo; Bar }\npub fn m(v : Local) -> Int { match v { Local::Foo => 7; _ => 7 } }\npub fn main(w : World) -> Int { io_println(w, (m(Local::Bar) + use_ok() + f00()).to_string()); 0 }\n")
    run_cmd(sel17, c_tr, ["build", "--jobs", "1", "-o", sel17 / "bt", sel17 / "client"], 0, "whole: absent")
    s17_dep.write_text(s17_base + "enum Hidden { Foo }\n")
    run_cmd(sel17, c_tr, ["build", "--jobs", "1", "-o", sel17 / "bt", sel17 / "client"], 1, "E_TYPE_MISMATCH", "E_UNKNOWN_IDENT")
    return "17-file selective check absent dep: passed"


def task_dual():
    # 2. Dual-source testmeta (prod view + test view, zero-test NONE, need[tk] workspace -> -p client).
    dual = Path(tmp) / "dual"
    for pkg in ("dep", "support", "client", "app"):
        (dual / pkg / "src").mkdir(parents=True)
        man = f'[package]\nname = "{pkg}"\nversion = "0.1.0"\n'
        if pkg == "client":
            man += '[dependencies]\ndep = { path = "../dep" }\n[dev-dependencies]\nsupport = { path = "../support" }\n'
        elif pkg == "app":
            man += '[dependencies]\nclient = { path = "../client" }\n'
        (dual / pkg / "pion.toml").write_text(man)
    (dual / "pion.toml").write_text('[workspace]\nmembers = ["dep", "support", "client", "app"]\n')
    d_dep = dual / "dep/src/lib.pion"
    d_sup = dual / "support/src/lib.pion"
    d_sup_base = dep_common + "pub fn sup_ok() -> Int { 9 }\n"
    d_dep.write_text(dep_common)
    d_sup.write_text(d_sup_base)
    (dual / "client/src/a.pion").write_text('import "dep" as Local\npub fn ok_dep() -> Int { Local::pad1() }\n')
    (dual / "client/src/main.pion").write_text("pub struct Local { n : Int }\npub fn Local::get_score() -> Int { 7 }\npub fn run_prod() -> Int { Local::get_score() + ok_dep() }\n")
    d_extra = dual / "client/src/extra_test.pion"
    d_extra_with_test = 'import "support" as Local\npub fn t_sup() -> Int { Local::sup_ok() }\ntest "dual" { debug_assert(t_sup() == 9 && run_prod() == 8, "ok") }\n'
    d_extra_no_test = 'import "support" as Local\npub fn t_sup() -> Int { Local::sup_ok() }\n'
    (dual / "app/src/main.pion").write_text('import "client" as c\npub fn main(w : World) -> Int { io_println(w, c::run_prod().to_string()); 0 }\ntest "app" { debug_assert(c::run_prod() == 8, "ok") }\n')

    # 2a. Direct test -p client (!need[tk]) with prod dep + dev-dep test alias override.
    d_extra.write_text(d_extra_with_test)
    c_d1 = dual / "cas-direct"
    run_cmd(dual, c_d1, ["test", "-p", "client"], 0, "[cas] testmeta=client MISS ")
    run_cmd(dual, c_d1, ["test", "-p", "client"], 0, "[cas] testmeta=client HIT ")
    d_dep.write_text(dep_common + "fn get_score() -> Int { 1 }\n")
    run_cmd(dual, c_d1, ["test", "-p", "client"], 1, "E_PRIVATE_SYMBOL", "E_UNKNOWN_IDENT")
    d_dep.write_text(dep_common)
    d_sup.write_text(d_sup_base + "fn get_score() -> Int { 1 }\n")
    run_cmd(dual, c_d1, ["test", "-p", "client"], 1, "E_PRIVATE_SYMBOL", "E_UNKNOWN_IDENT")
    d_sup.write_text(d_sup_base)
    # 2b. Zero-test NONE testmeta preserves prod absent dep.
    d_extra.write_text(d_extra_no_test)
    c_d2 = dual / "cas-none"
    run_cmd(dual, c_d2, ["test", "-p", "client"], 0, "[cas] testmeta=client MISS ")
    run_cmd(dual, c_d2, ["test", "-p", "client"], 0, "[cas] testmeta=client HIT none ")
    d_dep.write_text(dep_common + "fn get_score() -> Int { 1 }\n")
    run_cmd(dual, c_d2, ["test", "-p", "client"], 1, "E_PRIVATE_SYMBOL", "E_UNKNOWN_IDENT")
    d_dep.write_text(dep_common)
    # 2c. Workspace run (need[tk] == true for client because app depends on client) -> test -p client.
    d_extra.write_text(d_extra_with_test)
    c_d3 = dual / "cas-ws"
    run_cmd(dual, c_d3, ["test", "--workspace"], 0, "[cas] testmeta=client MISS ")
    d_dep.write_text(dep_common + "fn get_score() -> Int { 1 }\n")
    run_cmd(dual, c_d3, ["test", "-p", "client"], 1, "E_PRIVATE_SYMBOL", "E_UNKNOWN_IDENT")
    run_cmd(dual, dual / "cas-ws-cold", ["test", "-p", "client", "--no-test-cache"], 1, "E_PRIVATE_SYMBOL", "E_UNKNOWN_IDENT")
    return "dual-source testmeta: passed"


def task_vars():
    # 3. Variant-only absent dep (pub let Foo + Local::Foo()), private enum variant
    #    shadowing (@pion-shadow variant:), and no permanent MISS on match 7 { D::Foo => ... }.
    vs = Path(tmp) / "vars"
    for pkg in ("dep", "client"):
        (vs / pkg / "src").mkdir(parents=True)
        man = f'[package]\nname = "{pkg}"\nversion = "0.1.0"\n'
        if pkg == "client":
            man += '[dependencies]\ndep = { path = "../dep" }\n'
        (vs / pkg / "pion.toml").write_text(man)
    (vs / "pion.toml").write_text('[workspace]\nmembers = ["dep", "client"]\n')
    v_dep = vs / "dep/src/lib.pion"
    v_cli = vs / "client/src/main.pion"
    v_base_let = dep_common + "pub let Foo : Int = 7\n"
    v_cli_call = """import "dep" as Local
    pub struct Local { n : Int }
    pub fn Local::Foo() -> Int { 8 }
    pub fn run() -> Int { Local::Foo() + Local::pad1() }
    pub fn main(w : World) -> Int { io_println(w, run().to_string()); 0 }
    test "vcall" { debug_assert(run() == 9, "ok") }
    """
    v_dep.write_text(v_base_let)
    v_cli.write_text(v_cli_call)
    for name, args, tag in (
        ("check", ["check", "--workspace", vs], "[cas-check] pkg=client"),
        ("check-tests", ["check", "--include-tests", "--workspace", vs], "[cas-check] pkg=client"),
        ("lint", ["lint", "--workspace", vs], ""),
    ):
        c = vs / f"cas-p13a-{name}"
        v_dep.write_text(v_base_let)
        run_cmd(vs, c, args, 0, f"{tag} MISS " if tag else "")
        run_cmd(vs, c, args, 0, f"{tag} HIT " if tag else "")
        v_dep.write_text(v_base_let + "enum Hidden { Foo }\n")
        run_cmd(vs, c, args, 1, "E_PRIVATE_SYMBOL", "E_UNKNOWN_IDENT")
        run_cmd(vs, vs / f"cas-p13a-{name}-cold", args, 1, "E_PRIVATE_SYMBOL", "E_UNKNOWN_IDENT")

    v_base_enum = dep_common + "pub enum Visible { Foo; Bar }\n"
    v_cli_enum = """import "dep" as D
    pub fn run() -> Int { match D::Foo { D::Foo => 7; _ => 0 } }
    pub fn main(w : World) -> Int { io_println(w, run().to_string()); 0 }
    """
    v_dep.write_text(v_base_enum)
    v_cli.write_text(v_cli_enum)
    for name, args, tag in (
        ("check", ["check", "--workspace", vs], "[cas-check] pkg=client"),
        ("lint", ["lint", "--workspace", vs], ""),
        ("qtypes", ["query", "types", "--json", vs / "client"], "[cas-check] pkg=dep"),
    ):
        c = vs / f"cas-p13b-{name}"
        v_dep.write_text(v_base_enum)
        run_cmd(vs, c, args, 0, f"{tag} MISS " if tag else "")
        run_cmd(vs, c, args, 0, f"{tag} HIT " if tag else "")
        v_dep.write_text(v_base_enum + "enum Hidden { Foo }\n")
        run_cmd(vs, c, args, 1, "E_PRIVATE_SYMBOL", "E_UNKNOWN_IDENT")
        run_cmd(vs, vs / f"cas-p13b-{name}-cold", args, 1, "E_PRIVATE_SYMBOL", "E_UNKNOWN_IDENT")

    v_cli_match_let = """import "dep" as D
    pub fn run() -> Int { match 7 { D::Foo => 7; _ => 0 } }
    pub fn main(w : World) -> Int { io_println(w, run().to_string()); 0 }
    test "mlet" { debug_assert(run() == 7, "ok") }
    """
    v_dep.write_text(v_base_let)
    v_cli.write_text(v_cli_match_let)
    for name, args, tag in (
        ("check", ["check", "--workspace", vs], "[cas-check] pkg=client"),
        ("check-tests", ["check", "--include-tests", "--workspace", vs], "[cas-check] pkg=client"),
        ("build", ["build", "-o", vs / "mlbin", vs / "client"], "[cas] pkg=client"),
        ("test", ["test", "--workspace", vs], "[cas] testmeta=client"),
    ):
        c = vs / f"cas-p21-{name}"
        v_dep.write_text(v_base_let)
        run_cmd(vs, c, args, 0, f"{tag} MISS ")
        run_cmd(vs, c, args, 0, f"{tag} HIT ")
        v_dep.write_text(v_base_let + "fn unrelated() -> Int { 42 }\n")
        run_cmd(vs, c, args, 0, f"{tag} HIT ")
        v_dep.write_text(v_base_let + "enum Hidden { Foo }\n")
        run_cmd(vs, c, args, 1, "E_PRIVATE_SYMBOL", "E_UNKNOWN_IDENT")
    v_ord1 = dep_common + "enum Hidden { Foo }\npub enum Visible { Foo }\n"
    v_ord2 = dep_common + "pub enum Visible { Foo }\nenum Hidden { Foo }\n"
    v_cli.write_text(v_cli_enum)
    for name, args, tag in (
        ("check", ["check", "--workspace", vs], "[cas-check] pkg=client"),
        ("check-tests", ["check", "--include-tests", "--workspace", vs], "[cas-check] pkg=client"),
        ("lint", ["lint", "--workspace", vs], ""),
        ("qtypes", ["query", "types", "--json", vs / "client"], "[cas-check] pkg=dep"),
    ):
        c = vs / f"cas-ord-hp-{name}"
        v_dep.write_text(v_ord1)
        run_cmd(vs, c, args, 0, f"{tag} MISS " if tag else "")
        v_dep.write_text(v_ord2)
        run_cmd(vs, c, args, 1, "E_PRIVATE_SYMBOL")
        run_cmd(vs, vs / f"cas-ord-hp-{name}-cold", args, 1, "E_PRIVATE_SYMBOL")
    v_pub1 = dep_common + "pub enum PubB { Shared }\npub enum PubA { Shared }\n"
    v_pub2 = dep_common + "pub enum PubA { Shared }\npub enum PubB { Shared }\n"
    v_cli.write_text('import "dep" as D\npub fn run() -> Int { let x : D::PubA = D::Shared; match x { D::Shared => 7 } }\npub fn main(w : World) -> Int { io_println(w, run().to_string()); 0 }\n')
    c_pp = vs / "cas-ord-pp-check"
    v_dep.write_text(v_pub1)
    run_cmd(vs, c_pp, ["check", "--workspace", vs], 0, "[cas-check] pkg=client MISS ")
    v_dep.write_text(v_pub2)
    run_cmd(vs, c_pp, ["check", "--workspace", vs], 1, "E_TYPE_MISMATCH")
    run_cmd(vs, vs / "cas-ord-pp-check-cold", ["check", "--workspace", vs], 1, "E_TYPE_MISMATCH")
    return "variant absent/shadow + match-const HIT: passed"

tasks = [
    lambda: task_priv_lookup("check"),
    lambda: task_priv_lookup("build"),
    lambda: task_priv_lookup("test"),
    lambda: task_gen_lookup("check"),
    lambda: task_gen_lookup("build"),
    lambda: task_gen_lookup("test"),
    lambda: task_absent("plain", dep_common),
    lambda: task_absent("generic", dep_generic),
    task_sel17,
    task_dual,
    task_vars,
]
jobs = min(usable_cpus(), 4)
if jobs <= 1:
    for fn in tasks:
        print(fn(), flush=True)
else:
    with ThreadPoolExecutor(max_workers=jobs) as pool:
        futs = [pool.submit(fn) for fn in tasks]
        for fut in futs:
            print(fut.result(), flush=True)
PY
}

_p33_cpus="$(usable_cpus)"
if [ "$_p33_cpus" -ge 2 ]; then
  _p33_sh_dir="$TMP_DIR/sh_cases"
  mkdir -p "$_p33_sh_dir/cas"
  _p33_py_rc=0
  _p33_sh_rc=0
  _p33_sh_pid=""
  trap 'if [ -n "${_p33_sh_pid:-}" ]; then kill "$_p33_sh_pid" 2>/dev/null || true; wait "$_p33_sh_pid" 2>/dev/null || true; fi; rm -rf "$TMP_DIR"' EXIT
  (
    set -eu
    TMP_DIR="$_p33_sh_dir"
    export PION_CACHE_DIR="$_p33_sh_dir/cas"
    run_shell_cases
  ) >"$TMP_DIR/sh_cases.log" 2>&1 &
  _p33_sh_pid=$!
  run_py_cases || _p33_py_rc=$?
  wait "$_p33_sh_pid" || _p33_sh_rc=$?
  _p33_sh_pid=""
  trap 'rm -rf "$TMP_DIR"' EXIT
  cat "$TMP_DIR/sh_cases.log"
  [ "$_p33_py_rc" -eq 0 ] && [ "$_p33_sh_rc" -eq 0 ] || exit 1
  GC_SIZE="$(cat "$_p33_sh_dir/gc_size")"
else
  run_py_cases
  run_shell_cases
  GC_SIZE="$(cat "$TMP_DIR/gc_size")"
fi

echo "p33b_incremental_cas: ALL PASSED (check 6/6 cold->warm->body-edit->err-no-cache + wasm32 5-pkg .ssa/.wasm CAS + P34-B single-pkg unit CAS soundness + P35-B section GC size=${GC_SIZE}B)"
