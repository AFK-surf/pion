#!/bin/sh
# PR-3 E2E: Multi-package workspace parallel build (Contract A & Contract B)
# Contract A: Isolated identical initial CAS, --jobs 1 vs --jobs 4 byte-for-byte SHA-256 parity:
#   1. Cold empty CAS build (diamond, Native + Wasm32)
#   2. Full hot CAS rebuild
#   3. Single-package private edit semi-hot rebuild
#   4. Public interface change rebuild
#   5. Legitimate empty .pionstub (pub generic fn) + empty .pionsig (no pub items)
#   6. P96 Case 6 non-empty stub (cold & hot)
#   7. Forced "2 parallel worker MISS upstreams -> sole ready downstream in parent" P96 Case 6
#   8. Diamond alias workspace (Native + Wasm32)
#   9. Simultaneous dual compile errors (deterministic minimum topo-index arbitration)
#  10. Wasm32 tight cache budget (PION_CACHE_MAX_KB=1, cold & partial-hit parity)
#  11. UTF-8 non-ASCII cache directory path parity
# Contract B: FIFO-synchronized concurrency (ZERO sleep):
#   1. Dual external processes racing on shared CAS (incl. legitimate 0-byte .pionsig/.pionstub)
#   2. Parent SIGKILL pre-publish barrier (worker exits, 0 partial CAS, .lock-based stage GC)
set -eu
# Exercise object-only link reuse across changes to the raw package tree.
export PION_NO_PROVENANCE=1
# This suite counts links, test-binary runs, batches and CAS files: run every
# test (the `testres/` cache would serve unchanged pure passes without them).
export PION_NO_TEST_CACHE=1
. "$(dirname -- "$0")/../lib.sh"

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  */*) PIONC="$(CDPATH= cd -- "$(dirname -- "$PIONC")" && pwd)/$(basename -- "$PIONC")" ;;
esac
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
WASM_RT="$ROOT_DIR/runtime/pion_wasm_rt.mjs"

# Force real multi-process worker dispatch even on tiny synthetic E2E fixtures;
# we also explicitly verify the default threshold path at the end.
export PION_WS_PAR_MIN_PKG_BYTES=1

TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

# Read both manifests in one interpreter. A single directory checks for
# leaked temporary files after the shared-CAS race (B.1).
assert_cas_parity() {
  python3 -S - "$@" <<'PY'
import hashlib, os, sys

def manifest(root):
    rows = []
    for sub in ("sig", "ssa", "obj"):
        d = os.path.join(root, sub)
        if not os.path.isdir(d):
            continue
        for fn in sorted(os.listdir(d)):
            if ".tmp." in fn:
                raise SystemExit(f"FAIL: leftover tmp file in CAS: {sub}/{fn}")
            if fn.endswith(".osha"):
                continue
            with open(os.path.join(d, fn), "rb") as f:
                rows.append(f"{sub}/{fn} {hashlib.sha256(f.read()).hexdigest()}\n")
    return rows

label, *roots = sys.argv[1:]
if label == "B.1":
    manifest(roots[0])
else:
    left, right = map(manifest, roots)
    if left != right:
        import difflib
        sys.stderr.writelines(difflib.unified_diff(left, right, *roots))
        raise SystemExit(f"FAIL [{label}]: CAS manifest mismatch between --jobs 1 and --jobs 4")
PY
}

# A Native CAS must keep 0 bytes in cas/ssa/ (Contract C, both halves).
assert_ssa_empty() {
  _label="$1"
  _cdir="$2"
  if [ -d "$_cdir/ssa" ]; then
    for _e in "$_cdir/ssa"/* "$_cdir/ssa"/.*; do
      [ -e "$_e" ] || [ -L "$_e" ] || continue
      case "${_e##*/}" in .|..) continue ;; esac
      echo "FAIL [$_label]: expected 0 files in $_cdir/ssa, found:" >&2
      ls -la "$_cdir/ssa" >&2
      exit 1
    done
  fi
}

workspace_cases() {

# --- Build diamond workspace fixture ---
WS_D="$TMP_DIR/ws_diamond"
mkdir -p "$WS_D/base/src" "$WS_D/left/src" "$WS_D/right/src" "$WS_D/app/src"
wf > "$WS_D/base/pion.toml" <<'EOF'
[package]
name = "base"
version = "0.1.0"
EOF
wf > "$WS_D/base/src/lib.pion" <<'EOF'
pub fn seed(x : Int) -> Int {
  x * 3 + 7
}
EOF
wf > "$WS_D/left/pion.toml" <<'EOF'
[package]
name = "left"
version = "0.1.0"

[dependencies]
b = { package = "base", path = "../base" }
EOF
wf > "$WS_D/left/src/lib.pion" <<'EOF'
import "b"

fn priv_adj(v : Int) -> Int {
  v + 10
}

pub fn calc_left(x : Int) -> Int {
  priv_adj(b::seed(x))
}
EOF
wf > "$WS_D/right/pion.toml" <<'EOF'
[package]
name = "right"
version = "0.1.0"

[dependencies]
b2 = { package = "base", path = "../base" }
EOF
wf > "$WS_D/right/src/lib.pion" <<'EOF'
import "b2"

pub fn calc_right(x : Int) -> Int {
  b2::seed(x) * 2 + 5
}
EOF
wf > "$WS_D/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
l = { package = "left", path = "../left" }
r = { package = "right", path = "../right" }
EOF
wf > "$WS_D/app/src/main.pion" <<'EOF'
import "l"
import "r"

pub fn main(w : World) -> Int {
  let v = l::calc_left(10) + r::calc_right(10)
  io_println(w, "diamond=" + v.to_string())
  0
}
EOF

# 0. Check 1/1 linker determinism baseline (reusing CAS_A1_J1/a1_j1 for A.1)
CAS_A1_J1="$TMP_DIR/cas_a1_j1"
CAS_B2="$TMP_DIR/cas_base2"
mkdir -p "$CAS_A1_J1" "$CAS_B2"
e2e_seed_ccver "$CAS_A1_J1"
e2e_seed_ccver "$CAS_B2"
PION_CACHE_DIR="$CAS_A1_J1" "$PIONC" build --jobs 1 -o "$TMP_DIR/a1_j1" "$WS_D/app"
PION_CACHE_DIR="$CAS_B2" "$PIONC" build --jobs 1 -o "$TMP_DIR/bin_b2" "$WS_D/app"
LINKER_DET=0
if cmp -s "$TMP_DIR/a1_j1" "$TMP_DIR/bin_b2"; then
  LINKER_DET=1
else
  [ "$?" -eq 1 ] || exit 1
fi
echo "ws_parallel_build: host linker 1/1 determinism=$LINKER_DET"

# --- Contract A.1: Cold empty CAS build (Native + Wasm32) ---
CAS_A1_J4="$TMP_DIR/cas_a1_j4"
mkdir -p "$CAS_A1_J4"
e2e_seed_ccver "$CAS_A1_J4"
PION_CACHE_DIR="$CAS_A1_J4" "$PIONC" build --jobs 4 -o "$TMP_DIR/a1_j4" "$WS_D/app"
assert_cas_parity "A.1-native-cold" "$CAS_A1_J1" "$CAS_A1_J4"
if [ "$LINKER_DET" -eq 1 ]; then
  cmp "$TMP_DIR/a1_j1" "$TMP_DIR/a1_j4"
fi
test "$("$TMP_DIR/a1_j1")" = "diamond=126"
test "$("$TMP_DIR/a1_j4")" = "diamond=126"

if command -v node >/dev/null 2>&1; then
  CAS_W1="$TMP_DIR/cas_w1"
  CAS_W4="$TMP_DIR/cas_w4"
  mkdir -p "$CAS_W1" "$CAS_W4"
  e2e_seed_ccver "$CAS_W1"
  e2e_seed_ccver "$CAS_W4"
  PION_CACHE_DIR="$CAS_W1" "$PIONC" build --jobs 1 --target wasm32 -o "$TMP_DIR/a1_j1.wasm" "$WS_D/app"
  PION_CACHE_DIR="$CAS_W4" "$PIONC" build --jobs 4 --target wasm32 -o "$TMP_DIR/a1_j4.wasm" "$WS_D/app"
  assert_cas_parity "A.1-wasm-cold" "$CAS_W1" "$CAS_W4"
  cmp "$TMP_DIR/a1_j1.wasm" "$TMP_DIR/a1_j4.wasm"
  test "$(node "$WASM_RT" "$TMP_DIR/a1_j4.wasm")" = "diamond=126"
fi
echo "Contract A.1 (cold diamond Native + Wasm32): OK"

# A worker publishes a stub, while a serial build retains the original AST.
# Keep four non-generic functions in left so its generic body goes through a stub.
WS_OR="$TMP_DIR/ws_or"
cp -R "$WS_D" "$WS_OR"
cat >> "$WS_OR/left/src/lib.pion" <<'EOF'
pub enum Key { A; B; C; D }
pub fn lo() -> Int { 1 }
pub fn hi() -> Int { 2 }
pub fn select[T](x : T, key : Int) -> Int {
  let f = fn(k : Key) -> Int {
    match k {
      Key::A | Key::B => calc_left(lo()) + calc_left(key)
      Key::C | Key::D if key > 0 => lo()
      _ => hi()
    }
  }
  f(if key > 0 { Key::A } else { Key::B })
}
EOF
wf > "$WS_OR/app/src/main.pion" <<'EOF'
import "l"
import "r"
pub fn main(w : World) -> Int {
  io_println(w, l::select(true, r::calc_right(10)).to_string())
  0
}
EOF
for run in 1a 2a 2b; do
  PION_NO_WASM_OPT=1 PION_CACHE_DIR="$TMP_DIR/or_$run" "$PIONC" build --release \
    --jobs "${run%?}" --target wasm32 --emit-ssa "$TMP_DIR/$run.ssa" -o "$TMP_DIR/$run.wasm" "$WS_OR/app"
  if [ "$run" != 1a ]; then
    cmp "$TMP_DIR/1a.ssa" "$TMP_DIR/$run.ssa"
    cmp "$TMP_DIR/1a.wasm" "$TMP_DIR/$run.wasm"
  fi
done
echo "Contract A.1 (generic or-pattern stub, cold Wasm32): OK"

# --- Contract A.2: Full hot CAS rebuild ---
PION_CACHE_DIR="$CAS_A1_J1" "$PIONC" build --jobs 1 -o "$TMP_DIR/a2_j1" "$WS_D/app"
PION_CACHE_DIR="$CAS_A1_J4" "$PIONC" build --jobs 4 -o "$TMP_DIR/a2_j4" "$WS_D/app"
assert_cas_parity "A.2-native-hot" "$CAS_A1_J1" "$CAS_A1_J4"
test "$("$TMP_DIR/a2_j4")" = "diamond=126"
echo "Contract A.2 (full hot CAS): OK"

# --- Contract A.3: Single-package private edit semi-hot rebuild ---
wf > "$WS_D/left/src/lib.pion" <<'EOF'
import "b"

fn priv_adj(v : Int) -> Int {
  v + 20
}

pub fn calc_left(x : Int) -> Int {
  priv_adj(b::seed(x))
}
EOF
PION_CACHE_DIR="$CAS_A1_J1" "$PIONC" build --jobs 1 -o "$TMP_DIR/a3_j1" "$WS_D/app"
PION_CACHE_DIR="$CAS_A1_J4" "$PIONC" build --jobs 4 -o "$TMP_DIR/a3_j4" "$WS_D/app"
assert_cas_parity "A.3-semi-hot-private" "$CAS_A1_J1" "$CAS_A1_J4"
test "$("$TMP_DIR/a3_j1")" = "diamond=136"
test "$("$TMP_DIR/a3_j4")" = "diamond=136"
echo "Contract A.3 (single-package private edit): OK"

# --- Contract A.4: Public interface change ---
wf > "$WS_D/left/src/lib.pion" <<'EOF'
import "b"

pub fn calc_left(x : Int, y : Int) -> Int {
  b::seed(x) + y
}
EOF
wf > "$WS_D/app/src/main.pion" <<'EOF'
import "l"
import "r"

pub fn main(w : World) -> Int {
  let v = l::calc_left(10, 3) + r::calc_right(10)
  io_println(w, "diamond=" + v.to_string())
  0
}
EOF
PION_CACHE_DIR="$CAS_A1_J1" "$PIONC" build --jobs 1 -o "$TMP_DIR/a4_j1" "$WS_D/app"
PION_CACHE_DIR="$CAS_A1_J4" "$PIONC" build --jobs 4 -o "$TMP_DIR/a4_j4" "$WS_D/app"
assert_cas_parity "A.4-pub-iface-change" "$CAS_A1_J1" "$CAS_A1_J4"
test "$("$TMP_DIR/a4_j1")" = "diamond=119"
test "$("$TMP_DIR/a4_j4")" = "diamond=119"
echo "Contract A.4 (public interface change): OK"

# --- Contract A.10: Wasm32 PION_CACHE_MAX_KB=1 tight-budget regression (cold & partial-hit) ---
if command -v node >/dev/null 2>&1; then
  CAS_WM1="$TMP_DIR/cas_wmax1_j1"
  CAS_WM4="$TMP_DIR/cas_wmax1_j4"
  mkdir -p "$CAS_WM1" "$CAS_WM4"
  e2e_seed_ccver "$CAS_WM1"
  e2e_seed_ccver "$CAS_WM4"
  PION_CACHE_MAX_KB=1 PION_CACHE_DIR="$CAS_WM1" "$PIONC" build --jobs 1 --target wasm32 -o "$TMP_DIR/wm1_cold.wasm" "$WS_D/app"
  PION_CACHE_MAX_KB=1 PION_CACHE_DIR="$CAS_WM4" "$PIONC" build --jobs 4 --target wasm32 -o "$TMP_DIR/wm4_cold.wasm" "$WS_D/app"
  cmp "$TMP_DIR/wm1_cold.wasm" "$TMP_DIR/wm4_cold.wasm"
  test "$(node "$WASM_RT" "$TMP_DIR/wm4_cold.wasm")" = "diamond=119"
  # Second build against the 1KB-evicted CAS (partial-hit / re-eviction path)
  PION_CACHE_MAX_KB=1 PION_CACHE_DIR="$CAS_WM1" "$PIONC" build --jobs 1 --target wasm32 -o "$TMP_DIR/wm1_re.wasm" "$WS_D/app"
  PION_CACHE_MAX_KB=1 PION_CACHE_DIR="$CAS_WM4" "$PIONC" build --jobs 4 --target wasm32 -o "$TMP_DIR/wm4_re.wasm" "$WS_D/app"
  cmp "$TMP_DIR/wm1_re.wasm" "$TMP_DIR/wm4_re.wasm"
  test "$(node "$WASM_RT" "$TMP_DIR/wm4_re.wasm")" = "diamond=119"
  echo "Contract A.10 (Wasm32 PION_CACHE_MAX_KB=1 cold & partial-hit parity): OK"
fi

# --- Contract A.11: UTF-8 non-ASCII cache directory path parity ---
CAS_U1="$TMP_DIR/同一目录/cas_utf8_1"
CAS_U4="$TMP_DIR/同一目录/cas_utf8_4"
mkdir -p "$CAS_U1" "$CAS_U4"
e2e_seed_ccver "$CAS_U1"
e2e_seed_ccver "$CAS_U4"
PION_CACHE_DIR="$CAS_U1" "$PIONC" build --jobs 1 -o "$TMP_DIR/u_j1" "$WS_D/app"
PION_CACHE_DIR="$CAS_U4" "$PIONC" build --jobs 4 -o "$TMP_DIR/u_j4" "$WS_D/app"
assert_cas_parity "A.11-utf8-cache-dir" "$CAS_U1" "$CAS_U4"
test "$("$TMP_DIR/u_j1")" = "diamond=119"
test "$("$TMP_DIR/u_j4")" = "diamond=119"
echo "Contract A.11 (UTF-8 non-ASCII cache dir parity): OK"

# --- Contract A.12: SIGCHLD=SIG_IGN regression (graceful serial fallback, byte-identical Wasm32) ---
if command -v node >/dev/null 2>&1; then
  CAS_SIG4="$TMP_DIR/cas_sigchld_4"
  mkdir -p "$CAS_SIG4"
  e2e_seed_ccver "$CAS_SIG4"
  # Reuse wm1_cold.wasm from A.10 (same mutated WS_D/app, --jobs 1 --target wasm32).
  python3 -S - "$PIONC" "$CAS_SIG4" "$TMP_DIR/sig4.wasm" "$WS_D/app" <<'PY'
import os, signal, subprocess, sys
pionc, cas_dir, out_wasm, app_dir = sys.argv[1:5]
signal.signal(signal.SIGCHLD, signal.SIG_IGN)
env = os.environ.copy()
env["PION_CACHE_DIR"] = cas_dir
p = subprocess.run([pionc, "build", "--jobs", "4", "--target", "wasm32", "-o", out_wasm, app_dir], env=env, capture_output=True, text=True)
assert p.returncode == 0, f"FAIL [A.12 SIGCHLD=SIG_IGN]: rc={p.returncode}\nSTDOUT:{p.stdout}\nSTDERR:{p.stderr}"
PY
  cmp "$TMP_DIR/wm1_cold.wasm" "$TMP_DIR/sig4.wasm"
  test "$(node "$WASM_RT" "$TMP_DIR/sig4.wasm")" = "diamond=119"
  echo "Contract A.12 (SIGCHLD=SIG_IGN graceful fallback parity): OK"
fi

# --- Contract B.3: .gc.lock fail-closed (both stage creation and GC fail closed when .gc.lock is a directory) ---
# Reuse CAS_U1 (read-only) from A.11 (same mutated WS_D/app, cold --jobs 1).
CAS_FC4="$TMP_DIR/cas_gc_fc4"
mkdir -p "$CAS_FC4/ws_stage/.gc.lock" "$CAS_FC4/ws_stage/.pion_ws.999999.0"
e2e_seed_ccver "$CAS_FC4"
: > "$CAS_FC4/ws_stage/.pion_ws.999999.0/.lock"
printf 'preserve_me\n' > "$CAS_FC4/ws_stage/.pion_ws.999999.0/keep.txt"
PION_CACHE_DIR="$CAS_FC4" "$PIONC" build --jobs 4 -o "$TMP_DIR/fc_j4" "$WS_D/app"
assert_cas_parity "B.3-gc-lock-fail-closed" "$CAS_U1" "$CAS_FC4"
test "$("$TMP_DIR/fc_j4")" = "diamond=119"
test -f "$CAS_FC4/ws_stage/.pion_ws.999999.0/keep.txt"
echo "Contract B.3 (.gc.lock fail-closed on stage create & GC, serial fallback parity): OK"

# --- Contract C: Native CAS zero-byte ssa/ cleanup, Wasm32 ssa/ retention, concurrent temp-SSA safety & parallel c_sources ---

# C.1: Native workspace cold build leaves 0 bytes in cas/ssa/ and hot rebuild hits 100% obj/
CAS_C1="$TMP_DIR/cas_c1_nat"
mkdir -p "$CAS_C1"
e2e_seed_ccver "$CAS_C1"
PION_CACHE_DIR="$CAS_C1" "$PIONC" build --jobs 4 -o "$TMP_DIR/c1_cold" "$WS_D/app"
assert_ssa_empty "C.1-native-ws-cold" "$CAS_C1"
test "$(ls -1 "$CAS_C1/obj/"*.o | wc -l | tr -d ' ')" -ge 4
PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS_C1" "$PIONC" build --jobs 4 -o "$TMP_DIR/c1_hot" "$WS_D/app" 2>"$TMP_DIR/c1_hot.trace"
assert_ssa_empty "C.1-native-ws-hot" "$CAS_C1"
if grep -q '\[cas\] pkg=.* MISS ' "$TMP_DIR/c1_hot.trace"; then
  echo "FAIL [C.1]: expected 100% CAS HIT on hot Native rebuild, got MISS:" >&2
  cat "$TMP_DIR/c1_hot.trace" >&2
  exit 1
fi
grep -q '\[cas\] pkg=app HIT ' "$TMP_DIR/c1_hot.trace"
test "$("$TMP_DIR/c1_cold")" = "$("$TMP_DIR/c1_hot")"

# C.2: Single-package single-file & multi-file Native builds leave 0 bytes in cas/ssa/
CAS_C2S="$TMP_DIR/cas_c2_single"
mkdir -p "$CAS_C2S"
e2e_seed_ccver "$CAS_C2S"
wf > "$TMP_DIR/c2_single.pion" <<'EOF'
pub fn main(w : World) -> Int {
  io_println(w, "c2_single_ok")
  0
}
EOF
PION_CACHE_DIR="$CAS_C2S" "$PIONC" build -o "$TMP_DIR/c2_single_bin" "$TMP_DIR/c2_single.pion"
assert_ssa_empty "C.2-single-cold" "$CAS_C2S"
PION_CACHE_DIR="$CAS_C2S" "$PIONC" build -o "$TMP_DIR/c2_single_bin2" "$TMP_DIR/c2_single.pion"
assert_ssa_empty "C.2-single-hot" "$CAS_C2S"
test "$("$TMP_DIR/c2_single_bin2")" = "c2_single_ok"

CAS_C2M="$TMP_DIR/cas_c2_multi"
mkdir -p "$CAS_C2M" "$TMP_DIR/c2_multi"
e2e_seed_ccver "$CAS_C2M"
wf > "$TMP_DIR/c2_multi/a.pion" <<'EOF'
pub fn helper_a(x : Int) -> Int { x + 40 }
EOF
wf > "$TMP_DIR/c2_multi/b.pion" <<'EOF'
pub fn main(w : World) -> Int {
  io_println(w, "c2_multi=" + helper_a(2).to_string())
  0
}
EOF
PION_CACHE_DIR="$CAS_C2M" "$PIONC" build --jobs 2 -o "$TMP_DIR/c2_multi_bin" "$TMP_DIR/c2_multi/a.pion" "$TMP_DIR/c2_multi/b.pion"
assert_ssa_empty "C.2-multi-cold" "$CAS_C2M"
PION_CACHE_DIR="$CAS_C2M" "$PIONC" build --jobs 2 -o "$TMP_DIR/c2_multi_bin2" "$TMP_DIR/c2_multi/a.pion" "$TMP_DIR/c2_multi/b.pion"
assert_ssa_empty "C.2-multi-hot" "$CAS_C2M"
test "$("$TMP_DIR/c2_multi_bin2")" = "c2_multi=42"

# C.3: PION_KEEP_NATIVE_SSA=1 retains .ssa in cas/ssa/
CAS_C3="$TMP_DIR/cas_c3_keep"
mkdir -p "$CAS_C3"
e2e_seed_ccver "$CAS_C3"
PION_KEEP_NATIVE_SSA=1 PION_CACHE_DIR="$CAS_C3" "$PIONC" build --jobs 4 -o "$TMP_DIR/c3_bin" "$WS_D/app"
test "$(ls -1 "$CAS_C3/ssa/"*.ssa | wc -l | tr -d ' ')" -ge 4

# C.4: Wasm32 still writes and hits cas/ssa/
if command -v node >/dev/null 2>&1; then
  CAS_C4="$TMP_DIR/cas_c4_wasm"
  mkdir -p "$CAS_C4"
  e2e_seed_ccver "$CAS_C4"
  PION_CACHE_DIR="$CAS_C4" "$PIONC" build --jobs 4 --target wasm32 -o "$TMP_DIR/c4_cold.wasm" "$WS_D/app"
  test "$(ls -1 "$CAS_C4/ssa/"*.ssa | wc -l | tr -d ' ')" -ge 4
  PION_TRACE_CAS=1 PION_CACHE_DIR="$CAS_C4" "$PIONC" build --jobs 4 --target wasm32 -o "$TMP_DIR/c4_hot.wasm" "$WS_D/app" 2>"$TMP_DIR/c4_hot.trace"
  grep -q '\[cas-wasm\] pkg=app HIT ' "$TMP_DIR/c4_hot.trace"
  test "$(node "$WASM_RT" "$TMP_DIR/c4_hot.wasm")" = "$("$TMP_DIR/c1_cold")"
fi

# C.5: Two concurrent cold Native builds on the same shared CAS never delete each other's temp .ssa
CAS_C5="$TMP_DIR/cas_c5_race"
mkdir -p "$CAS_C5"
e2e_seed_ccver "$CAS_C5"
PION_CACHE_DIR="$CAS_C5" "$PIONC" build --jobs 4 -o "$TMP_DIR/c5_p1" "$WS_D/app" &
PID_C5_1=$!
PION_CACHE_DIR="$CAS_C5" "$PIONC" build --jobs 4 -o "$TMP_DIR/c5_p2" "$WS_D/app" &
PID_C5_2=$!
wait "$PID_C5_1"
wait "$PID_C5_2"
assert_ssa_empty "C.5-concurrent-race" "$CAS_C5"
test "$("$TMP_DIR/c5_p1")" = "$("$TMP_DIR/c5_p2")"

echo "Contract C.1-C.5 (Native zero-byte ssa/ cleanup, PION_KEEP_NATIVE_SSA=1, Wasm32 ssa/ retention, concurrent temp-SSA race): OK"

# --- Contract D.1: Overlapped background QBE workers build parity ---
CAS_QOV1="$TMP_DIR/cas_qov_1"
CAS_QOV4="$TMP_DIR/cas_qov_4"
mkdir -p "$CAS_QOV1" "$CAS_QOV4"
e2e_seed_ccver "$CAS_QOV1"
e2e_seed_ccver "$CAS_QOV4"
PION_CACHE_DIR="$CAS_QOV1" "$PIONC" build --release --jobs 1 -o "$TMP_DIR/qov_j1" "$WS_D/app"
PION_CACHE_DIR="$CAS_QOV4" PION_WS_QBE_OVERLAP_MIN_BYTES=1 "$PIONC" build --release --jobs 4 -o "$TMP_DIR/qov_j4" "$WS_D/app"
assert_cas_parity "D.1-qbe-overlap-build" "$CAS_QOV1" "$CAS_QOV4"
test "$("$TMP_DIR/qov_j4")" = "diamond=119"
}

ws_aux_cases() {
LOCK_HOLDER_PID=""
cleanup() {
  if [ -n "$LOCK_HOLDER_PID" ]; then
    kill "$LOCK_HOLDER_PID" 2>/dev/null || true
    wait "$LOCK_HOLDER_PID" 2>/dev/null || true
  fi
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT
# --- Contract A.5: Legitimate empty .pionstub (pub generic fn) + empty .pionsig ---
WS_E="$TMP_DIR/ws_empty_stub"
mkdir -p "$WS_E/g1/src" "$WS_E/g2/src" "$WS_E/nopub/src" "$WS_E/app/src"
wf > "$WS_E/g1/pion.toml" <<'EOF'
[package]
name = "g1"
version = "0.1.0"
EOF
wf > "$WS_E/g1/src/lib.pion" <<'EOF'
pub fn id1[T](x : T) -> T {
  x
}
EOF
wf > "$WS_E/g2/pion.toml" <<'EOF'
[package]
name = "g2"
version = "0.1.0"
EOF
wf > "$WS_E/g2/src/lib.pion" <<'EOF'
pub fn id2[T](x : T) -> T {
  x
}
EOF
wf > "$WS_E/nopub/pion.toml" <<'EOF'
[package]
name = "nopub"
version = "0.1.0"
EOF
wf > "$WS_E/nopub/src/lib.pion" <<'EOF'
fn internal_only() -> Int {
  42
}
EOF
wf > "$WS_E/app/pion.toml" <<'EOF'
[package]
name = "app_empty"
version = "0.1.0"

[dependencies]
g1 = { path = "../g1" }
g2 = { path = "../g2" }
nopub = { path = "../nopub" }
EOF
wf > "$WS_E/app/src/main.pion" <<'EOF'
import "g1"
import "g2"
import "nopub"

pub fn main(w : World) -> Int {
  let x = g1::id1(21) + g2::id2(21)
  io_println(w, "empty=" + x.to_string())
  0
}
EOF
CAS_E1="$TMP_DIR/cas_e1"
CAS_E4="$TMP_DIR/cas_e4"
mkdir -p "$CAS_E1" "$CAS_E4"
e2e_seed_ccver "$CAS_E1"
e2e_seed_ccver "$CAS_E4"
PION_CACHE_DIR="$CAS_E1" "$PIONC" build --jobs 1 -o "$TMP_DIR/e_j1" "$WS_E/app"
PION_CACHE_DIR="$CAS_E4" "$PIONC" build --jobs 4 -o "$TMP_DIR/e_j4" "$WS_E/app"
assert_cas_parity "A.5-empty-stub-and-sig" "$CAS_E1" "$CAS_E4"
test "$("$TMP_DIR/e_j4")" = "empty=42"
# Confirm 0-byte .pionstub files (pub generic fns g1/g2 + private-only nopub) and all .pionsig files were legitimately published.
python3 -S - "$CAS_E4/sig" <<'PY'
import os, sys
d = sys.argv[1]
zero_stubs = [f for f in os.listdir(d) if f.endswith(".pionstub") and os.path.getsize(os.path.join(d, f)) == 0]
sigs = [f for f in os.listdir(d) if f.endswith(".pionsig") and os.path.isfile(os.path.join(d, f))]
assert len(zero_stubs) >= 2, f"expected >=2 empty .pionstub files, got {zero_stubs}"
assert len(sigs) >= 4, f"expected >=4 .pionsig files, got {sigs}"
PY
# Pre-populate 0-byte .pionsig files for every package (simulating a concurrent publish race
# where an empty .pionsig already exists in CAS) and verify --jobs 4 overwrites/succeeds cleanly.
CAS_E_PRE="$TMP_DIR/cas_e_prezero"
mkdir -p "$CAS_E_PRE/sig"
e2e_seed_ccver "$CAS_E_PRE"
for f in "$CAS_E4/sig/"*.pionsig; do
  : > "$CAS_E_PRE/sig/$(basename "$f")"
done
PION_CACHE_DIR="$CAS_E_PRE" "$PIONC" build --jobs 4 -o "$TMP_DIR/e_prezero" "$WS_E/app"
assert_cas_parity "A.5-prezero-pionsig" "$CAS_E1" "$CAS_E_PRE"
test "$("$TMP_DIR/e_prezero")" = "empty=42"
echo "Contract A.5 (empty .pionstub & .pionsig + pre-populated 0-byte .pionsig): OK"

# --- Contract A.6 & A.7: P96 Case 6 (cold, hot, AND forced 2 worker MISS upstreams -> sole ready downstream in parent) ---
WS_P96="$TMP_DIR/ws_p96"
mkdir -p "$WS_P96/safe_helper/src" "$WS_P96/keep_helper/src" "$WS_P96/bridge/src" "$WS_P96/app/src"
wf > "$WS_P96/safe_helper/pion.toml" <<'EOF'
[package]
name = "safe_helper"
version = "0.1.0"
EOF
wf > "$WS_P96/safe_helper/src/lib.pion" <<'EOF'
pub fn inspect(v : StrView) -> Int {
  let mut acc = 0
  let mut i = 0
  while i < v.length() {
    acc = acc + v.code_unit_at(i).to_int()
    i += 1
  }
  acc + v.length()
}
EOF
wf > "$WS_P96/keep_helper/pion.toml" <<'EOF'
[package]
name = "keep_helper"
version = "0.1.0"
EOF
wf > "$WS_P96/keep_helper/src/lib.pion" <<'EOF'
pub fn inspect(v : StrView) -> StrView {
  let mut acc = 0
  let mut i = 0
  while i < v.length() {
    acc = acc + v.code_unit_at(i).to_int()
    i += 1
  }
  if acc < 0 {
    return "".as_view()
  }
  v
}
EOF
wf > "$WS_P96/bridge/pion.toml" <<'EOF'
[package]
name = "bridge"
version = "0.1.0"

[dependencies]
x = { package = "keep_helper", path = "../keep_helper" }
EOF
wf > "$WS_P96/bridge/src/lib.pion" <<'EOF'
import "x"

pub fn forward(v : StrView) -> StrView {
  x::inspect(v)
}
EOF
wf > "$WS_P96/app/pion.toml" <<'EOF'
[package]
name = "app_p96"
version = "0.1.0"

[dependencies]
x = { package = "safe_helper", path = "../safe_helper" }
bridge = { path = "../bridge" }
EOF
wf > "$WS_P96/app/src/main.pion" <<'EOF'
import "x"
import "bridge"

fn run_fwd(s : String) -> StrView {
  let _ = x::inspect(s.as_view())
  bridge::forward(s.as_view())
}

pub fn main(w : World) -> Int {
  let s = "alias-bridge-" + "999"
  let v = run_fwd(s)
  io_println(w, "p96c6=" + v.to_string())
  0
}
EOF

# A.6 Cold build: keep_helper & safe_helper are both wave-0 ready MISS -> workers!
# Then bridge (wave-1) -> app (wave-2, sole ready downstream in parent!).
CAS_P1="$TMP_DIR/cas_p96_1"
CAS_P4="$TMP_DIR/cas_p96_4"
mkdir -p "$CAS_P1" "$CAS_P4"
e2e_seed_ccver "$CAS_P1"
e2e_seed_ccver "$CAS_P4"
PION_CACHE_DIR="$CAS_P1" "$PIONC" build --release --jobs 1 -o "$TMP_DIR/p96_j1" "$WS_P96/app"
PION_CACHE_DIR="$CAS_P4" "$PIONC" build --release --jobs 4 -o "$TMP_DIR/p96_j4" "$WS_P96/app"
assert_cas_parity "A.6-p96-cold" "$CAS_P1" "$CAS_P4"
test "$("$TMP_DIR/p96_j4")" = "p96c6=alias-bridge-999"

# A.7 Forced: pre-warm ONLY keep_helper in both CASes, then build app with --jobs 1 vs --jobs 4.
# Now BOTH safe_helper AND bridge are simultaneously ready MISS (2 worker MISS upstreams),
# and app is the sole ready downstream that falls back to the parent!
CAS_F1="$TMP_DIR/cas_p96_forced_1"
CAS_F4="$TMP_DIR/cas_p96_forced_4"
mkdir -p "$CAS_F1" "$CAS_F4"
e2e_seed_ccver "$CAS_F1"
e2e_seed_ccver "$CAS_F4"
# Build keep_helper standalone into CAS_F1 and copy to CAS_F4 as identical initial cache.
PION_CACHE_DIR="$CAS_F1" "$PIONC" build --release --jobs 1 --emit-staticlib "$TMP_DIR/kh.a" "$WS_P96/keep_helper"
cp -R "$CAS_F1/." "$CAS_F4/"
PION_CACHE_DIR="$CAS_F1" "$PIONC" build --release --jobs 1 -o "$TMP_DIR/p96f_j1" "$WS_P96/app"
PION_CACHE_DIR="$CAS_F4" "$PIONC" build --release --jobs 4 -o "$TMP_DIR/p96f_j4" "$WS_P96/app"
assert_cas_parity "A.7-p96-2worker-to-parent" "$CAS_F1" "$CAS_F4"
test "$("$TMP_DIR/p96f_j4")" = "p96c6=alias-bridge-999"

# Hot rebuild of app against non-empty cached stubs
printf '// hot edit\n' >> "$WS_P96/app/src/main.pion"
PION_CACHE_DIR="$CAS_P1" "$PIONC" build --release --jobs 1 -o "$TMP_DIR/p96_hot_j1" "$WS_P96/app"
PION_CACHE_DIR="$CAS_P4" "$PIONC" build --release --jobs 4 -o "$TMP_DIR/p96_hot_j4" "$WS_P96/app"
assert_cas_parity "A.6-p96-hot" "$CAS_P1" "$CAS_P4"
test "$("$TMP_DIR/p96_hot_j4")" = "p96c6=alias-bridge-999"
echo "Contract A.6 & A.7 (P96 Case 6 cold/hot + 2-worker-MISS-to-parent): OK"

# --- Contract A.9: Simultaneous dual compile errors (minimum topo-index arbitration) ---
WS_ERR="$TMP_DIR/ws_dual_err"
mkdir -p "$WS_ERR/aa_first/src" "$WS_ERR/zz_second/src" "$WS_ERR/app/src"
wf > "$WS_ERR/aa_first/pion.toml" <<'EOF'
[package]
name = "aa_first"
version = "0.1.0"
EOF
# Make aa_first slightly larger so zz_second finishes faster in parallel,
# proving parent waits for aa_first and returns aa_first's diagnostic!
python3 -S - "$WS_ERR/aa_first/src/lib.pion" <<'PY'
import sys
lines = []
for i in range(400):
    lines.append(f"fn pad_{i}(x : Int) -> Int {{ x + {i} }}")
lines.append('pub fn first_bad() -> Int { "not_an_int_first" }')
with open(sys.argv[1], "w") as f:
    f.write("\n".join(lines) + "\n")
PY
wf > "$WS_ERR/zz_second/pion.toml" <<'EOF'
[package]
name = "zz_second"
version = "0.1.0"
EOF
wf > "$WS_ERR/zz_second/src/lib.pion" <<'EOF'
pub fn second_bad() -> Int {
  "not_an_int_second"
}
EOF
wf > "$WS_ERR/app/pion.toml" <<'EOF'
[package]
name = "app_err"
version = "0.1.0"

[dependencies]
aa_first = { path = "../aa_first" }
zz_second = { path = "../zz_second" }
EOF
wf > "$WS_ERR/app/src/main.pion" <<'EOF'
import "aa_first"
import "zz_second"

pub fn main(_w : World) -> Int {
  aa_first::first_bad() + zz_second::second_bad()
}
EOF
CAS_ERR1="$TMP_DIR/cas_err1"
CAS_ERR4="$TMP_DIR/cas_err4"
mkdir -p "$CAS_ERR1" "$CAS_ERR4"
e2e_seed_ccver "$CAS_ERR1"
e2e_seed_ccver "$CAS_ERR4"
set +e
ERR_J1=$(PION_CACHE_DIR="$CAS_ERR1" "$PIONC" build --jobs 1 -o "$TMP_DIR/err_j1" "$WS_ERR/app" 2>&1)
RC_E1=$?
ERR_J4=$(PION_CACHE_DIR="$CAS_ERR4" "$PIONC" build --jobs 4 -o "$TMP_DIR/err_j4" "$WS_ERR/app" 2>&1)
RC_E4=$?
set -e
test "$RC_E1" -ne 0
test "$RC_E4" -ne 0
if [ "$ERR_J1" != "$ERR_J4" ]; then
  echo "FAIL [A.9-dual-error]: --jobs 1 and --jobs 4 diagnostics differ" >&2
  echo "--- jobs 1 ---" >&2
  printf '%s\n' "$ERR_J1" >&2
  echo "--- jobs 4 ---" >&2
  printf '%s\n' "$ERR_J4" >&2
  exit 1
fi
printf '%s' "$ERR_J4" | grep -q "aa_first"
echo "Contract A.9 (dual error minimum topo-index arbitration): OK"

# --- Contract B.1: Dual external processes racing on shared CAS (FIFO start gate, zero sleep) ---
CAS_RACE="$TMP_DIR/cas_race"
mkdir -p "$CAS_RACE"
e2e_seed_ccver "$CAS_RACE"
RACE_F1="$TMP_DIR/race_go1.fifo"
RACE_F2="$TMP_DIR/race_go2.fifo"
mkfifo "$RACE_F1" "$RACE_F2"
(
  read _go < "$RACE_F1"
  PION_CACHE_DIR="$CAS_RACE" "$PIONC" build --jobs 4 -o "$TMP_DIR/race_out_1" "$WS_E/app"
) &
PID_R1=$!
(
  read _go < "$RACE_F2"
  PION_CACHE_DIR="$CAS_RACE" "$PIONC" build --jobs 4 -o "$TMP_DIR/race_out_2" "$WS_E/app"
) &
PID_R2=$!
printf 'go\n' > "$RACE_F1" &
P_W1=$!
printf 'go\n' > "$RACE_F2" &
P_W2=$!
wait "$P_W1" "$P_W2" "$PID_R1" "$PID_R2"
test "$("$TMP_DIR/race_out_1")" = "empty=42"
test "$("$TMP_DIR/race_out_2")" = "empty=42"
# Verify zero .tmp.* leftovers and valid 0-byte .pionsig / .pionstub
assert_cas_parity B.1 "$CAS_RACE"
echo "Contract B.1 (dual external process shared CAS race incl. empty sig/stub): OK"

# --- Contract B.2: Parent SIGKILL pre-publish barrier (FIFO, zero sleep) ---
CAS_KILL="$TMP_DIR/cas_kill"
BDIR="$TMP_DIR/barrier"
mkdir -p "$CAS_KILL/ws_stage" "$BDIR"
e2e_seed_ccver "$CAS_KILL"
mkfifo "$BDIR/ready.fifo" "$BDIR/release.fifo" "$BDIR/lock_ready.fifo" "$BDIR/lock_stop.fifo"
# Plant an active stage dir with a live flock on .lock, plus an unlocked stale stage dir
# sharing our live shell PID $$ (proving GC uses advisory .lock, not PID-namespace PID).
ACTIVE_STAGE="$CAS_KILL/ws_stage/.pion_ws.$$.999999"
UNLOCKED_SAME_PID_STAGE="$CAS_KILL/ws_stage/.pion_ws.$$.888888"
mkdir -p "$ACTIVE_STAGE" "$UNLOCKED_SAME_PID_STAGE"
printf 'active\n' > "$ACTIVE_STAGE/keep.txt"
: > "$UNLOCKED_SAME_PID_STAGE/.lock"
printf 'stale\n' > "$UNLOCKED_SAME_PID_STAGE/stale.txt"

python3 -S - "$ACTIVE_STAGE/.lock" "$BDIR/lock_ready.fifo" "$BDIR/lock_stop.fifo" <<'PY' &
import fcntl, os, sys
lock_path, ready_fifo, stop_fifo = sys.argv[1], sys.argv[2], sys.argv[3]
fd = os.open(lock_path, os.O_CREAT | os.O_RDWR, 0o644)
fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
with open(ready_fifo, "w") as f:
    f.write("locked\n")
with open(stop_fifo, "r") as f:
    f.read()
os.close(fd)
PY
LOCK_HOLDER_PID=$!
python3 -S - "$BDIR/lock_ready.fifo" "$LOCK_HOLDER_PID" <<'PY'
import errno, os, select, sys, time
fifo, pid_s = sys.argv[1], sys.argv[2]
pid = int(pid_s)
rfd = os.open(fifo, os.O_RDONLY | os.O_NONBLOCK)
buf = b""
deadline = time.monotonic() + 30.0
try:
    while b"\n" not in buf:
        rem = deadline - time.monotonic()
        if rem <= 0:
            raise AssertionError("FAIL: timed out waiting for lock holder on lock_ready.fifo")
        r, _, _ = select.select([rfd], [], [], min(0.1, rem))
        if r:
            try:
                chunk = os.read(rfd, 256)
            except OSError as e:
                if e.errno in (errno.EAGAIN, errno.EWOULDBLOCK):
                    continue
                raise
            if chunk:
                buf += chunk
                continue
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            raise AssertionError(f"FAIL: lock holder {pid} exited before signaling lock_ready.fifo")
finally:
    os.close(rfd)
PY

PION_TEST_WS_PRE_PUBLISH_BARRIER="$BDIR" \
  PION_CACHE_DIR="$CAS_KILL" \
  "$PIONC" build --jobs 4 -o "$TMP_DIR/kill_out" "$WS_E/app" >/dev/null 2>&1 &
PARENT_PID=$!

# Wait on ready.fifo with O_NONBLOCK + select timeout & parent-liveness check (zero sleep, never hangs),
# then SIGKILL parent and verify worker exits promptly via pidfd/kqueue.
python3 -S - "$BDIR/ready.fifo" "$PARENT_PID" "$CAS_KILL" <<'PY'
import errno, os, select, signal, sys, time
ready_fifo, ppid_s, cas_dir = sys.argv[1], sys.argv[2], sys.argv[3]
ppid = int(ppid_s)
rfd = os.open(ready_fifo, os.O_RDONLY | os.O_NONBLOCK)
buf = b""
deadline = time.monotonic() + 30.0
try:
    while b"\n" not in buf:
        rem = deadline - time.monotonic()
        if rem <= 0:
            raise AssertionError("FAIL: timed out waiting for worker on ready.fifo")
        r, _, _ = select.select([rfd], [], [], min(0.1, rem))
        if r:
            try:
                chunk = os.read(rfd, 256)
            except OSError as e:
                if e.errno in (errno.EAGAIN, errno.EWOULDBLOCK):
                    continue
                raise
            if chunk:
                buf += chunk
                continue
        # Check parent is still alive (not dead/zombie) while waiting
        try:
            os.kill(ppid, 0)
        except ProcessLookupError:
            raise AssertionError(f"FAIL: parent {ppid} exited before worker reached ready.fifo")
finally:
    os.close(rfd)
line = buf.decode("utf-8", errors="replace").splitlines()[0].strip()
assert line.isdigit(), f"FAIL: bad worker pid from ready.fifo: {line!r}"
wpid = int(line)
ws_stage = os.path.join(cas_dir, "ws_stage")
parent_stages = [d for d in os.listdir(ws_stage) if d.startswith(f".pion_ws.{ppid}.")]
assert len(parent_stages) == 1, f"expected 1 parent stage dir, got {parent_stages}"
# Watch worker exit without sleep using pidfd_open on Linux or kqueue on macOS.
if hasattr(os, "pidfd_open"):
    pfd = os.pidfd_open(wpid, 0)
    try:
        os.kill(ppid, signal.SIGKILL)
        r, _, _ = select.select([pfd], [], [], 10.0)
        assert r, f"FAIL: worker {wpid} did not exit within 10s after parent SIGKILL"
    finally:
        os.close(pfd)
elif hasattr(select, "kqueue"):
    kq = select.kqueue()
    try:
        kev = select.kevent(wpid, filter=select.KQ_FILTER_PROC, flags=select.KQ_EV_ADD | select.KQ_EV_ONESHOT, fflags=select.KQ_NOTE_EXIT)
        os.kill(ppid, signal.SIGKILL)
        evs = kq.control([kev], 1, 10.0)
        assert evs, f"FAIL: worker {wpid} did not exit within 10s after parent SIGKILL"
    finally:
        kq.close()
else:
    os.kill(ppid, signal.SIGKILL)
PY
wait "$PARENT_PID" 2>/dev/null || true

# Verify ZERO CAS files were published by the killed workers!
python3 -S - "$CAS_KILL" <<'PY'
import os, sys
cas = sys.argv[1]
for sub in ("sig", "ssa", "obj"):
    d = os.path.join(cas, sub)
    if os.path.isdir(d):
        ents = os.listdir(d)
        assert len(ents) == 0, f"FAIL: partial CAS artifact after parent SIGKILL: {sub}/{ents}"
PY

# Next build must lazily clean the dead parent's orphaned stage dir AND the unlocked same-PID stage dir,
# while preserving the flock-held ACTIVE_STAGE!
PION_CACHE_DIR="$CAS_KILL" "$PIONC" build --jobs 1 -o "$TMP_DIR/post_kill_out" "$WS_E/app"
test "$("$TMP_DIR/post_kill_out")" = "empty=42"
python3 -S - "$CAS_KILL/ws_stage" "$PARENT_PID" "$$" <<'PY'
import os, sys
ws_stage, dead_pid, live_pid = sys.argv[1], sys.argv[2], sys.argv[3]
ents = os.listdir(ws_stage)
dead_left = [d for d in ents if d.startswith(f".pion_ws.{dead_pid}.")]
unlocked_left = [d for d in ents if d == f".pion_ws.{live_pid}.888888"]
live_left = [d for d in ents if d == f".pion_ws.{live_pid}.999999"]
assert len(dead_left) == 0, f"FAIL: stale stage dir from dead PID {dead_pid} was not cleaned: {dead_left}"
assert len(unlocked_left) == 0, f"FAIL: unlocked stage dir with colliding PID was not cleaned: {unlocked_left}"
assert len(live_left) == 1, f"FAIL: flock-held active stage dir was removed: {ents}"
PY
printf 'stop\n' > "$BDIR/lock_stop.fifo"
wait "$LOCK_HOLDER_PID" 2>/dev/null || true
LOCK_HOLDER_PID=""
echo "Contract B.2 (parent SIGKILL barrier, zero partial CAS, .lock-based stale stage GC + active kept): OK"

# --- Default threshold check: tiny packages stay in-process (no ws_stage created) and stay byte-identical ---
CAS_DEF1="$TMP_DIR/cas_def1"
CAS_DEF4="$TMP_DIR/cas_def4"
mkdir -p "$CAS_DEF1" "$CAS_DEF4"
e2e_seed_ccver "$CAS_DEF1"
e2e_seed_ccver "$CAS_DEF4"
env -u PION_WS_PAR_MIN_PKG_BYTES PION_CACHE_DIR="$CAS_DEF1" "$PIONC" build --jobs 1 -o "$TMP_DIR/def_j1" "$WS_E/app"
env -u PION_WS_PAR_MIN_PKG_BYTES PION_CACHE_DIR="$CAS_DEF4" "$PIONC" build --jobs 4 -o "$TMP_DIR/def_j4" "$WS_E/app"
assert_cas_parity "default-threshold-small-pkgs" "$CAS_DEF1" "$CAS_DEF4"
test ! -d "$CAS_DEF4/ws_stage"
test "$("$TMP_DIR/def_j4")" = "empty=42"
echo "Default threshold small-pkg in-process fast-path: OK"

# --- Contract A.13: Cross-package cold vs hot `.pionstub` runtime parity (generic fns, escapes, ECall(EField), SForIn, SLetTuple, generic method & generic impl) ---
WS_STUB="$TMP_DIR/ws_stub_fidelity"
mkdir -p "$WS_STUB/up/src" "$WS_STUB/app/src"
wf > "$WS_STUB/up/pion.toml" <<'EOF'
[package]
name = "up"
version = "0.1.0"
EOF
wf > "$WS_STUB/up/src/lib.pion" <<'EOF'
pub struct Holder {
  f : (Int) -> Int
}
pub fn Holder::f(self : Holder, x : Int) -> Int {
  x + 1000
}
pub fn pad1() -> Int { 1 }
pub fn pad2() -> Int { 2 }
pub fn pad3() -> Int { 3 }
pub fn pad4() -> Int { 4 }

pub fn call_field[T](h : Holder, t : T, x : Int) -> Int {
  let _ = t
  (h.f)(x)
}

pub fn check_escapes[T](t : T, def_s~ : String = "\x1b[0m中文😀") -> String {
  let _ = t
  let c_nl : Char = '\n'
  let b_esc : Byte = b'\x1b'
  let c_sq : Char = '\''
  let c_bs : Char = '\\'
  let s_esc : String = "\x1b[0m"
  let u_lit : String = "中文😀"
  let u_interp : String = "前\{def_s}后"
  let b0 = def_s.code_unit_at(0)
  let s0 = s_esc.code_unit_at(0)
  "nl=" + c_nl.to_int().to_string() +
    ",esc=" + b_esc.to_int().to_string() +
    ",sq=" + c_sq.to_int().to_string() +
    ",bs=" + c_bs.to_int().to_string() +
    ",ds=" + b0.to_string() +
    ",ss=" + s0.to_string() +
    ",u=" + u_lit +
    ",ui=" + u_interp
}

pub fn sum_loops[T](xs : Array[Int], t : T) -> Int {
  let _ = t
  let mut acc = 0
  for x in xs {
    acc = acc + x
  }
  for i, x in xs {
    acc = acc + i * 10 + x
  }
  for let (a, b) = (0, 3); a < 1; acc = acc + b {
    acc = acc + b
    break
  }
  acc
}

pub trait Wrap {
  fn tag_of(self) -> Int
}
pub struct WBox {
  tag : Int
}
pub impl Wrap for WBox {
  fn tag_of(self) -> Int {
    self.tag
  }
}
let priv_bias : Int = 10
fn priv_helper(x : Int) -> Int {
  x + priv_bias
}
pub fn call_priv[T](x : Int, t : T) -> Int {
  let _ = t
  priv_helper(x)
}

pub fn WBox::wrap_id[T](self : WBox, y : T) -> T {
  let _ = self.tag
  y
}
pub fn WBox::add_tag[T](self : WBox, y : Int, t : T) -> Int {
  let _ = t
  self.tag + y
}
EOF
wf > "$WS_STUB/app/pion.toml" <<'EOF'
[package]
name = "app_stub"
version = "0.1.0"

[dependencies]
up = { path = "../up" }
EOF
wf > "$WS_STUB/app/src/main.pion" <<'EOF'
import "up"

pub fn main(w : World) -> Int {
  let h = up::Holder::{ f: fn(x : Int) -> Int { x + 1 } }
  let cf = up::call_field(h, 0, 5)
  let es = up::check_escapes(0)
  let lp = up::sum_loops([2, 4, 6], 0)
  let wb = up::WBox::{ tag: 9 }
  let wi = wb.add_tag(wb.wrap_id(77), "ok")
  let pv = up::call_priv(5, "p")
  io_println(w, "field=" + cf.to_string() + " " + es + " loop=" + lp.to_string() + " wrap=" + wi.to_string() + " priv=" + pv.to_string())
  0
}
EOF
CAS_STUB="$TMP_DIR/cas_stub_fidelity"
mkdir -p "$CAS_STUB"
e2e_seed_ccver "$CAS_STUB"
PION_CACHE_DIR="$CAS_STUB" "$PIONC" build --jobs 1 -o "$TMP_DIR/stub_cold" "$WS_STUB/app"
STUB_COLD_OUT="$("$TMP_DIR/stub_cold")"
echo "Contract A.13 cold=$STUB_COLD_OUT"
# Verify `up` actually emitted a non-empty `.pionstub` containing `call_field`
UP_STUB_FILE=$(grep -l "pub fn call_field" "$CAS_STUB"/sig/*.pionstub | head -n 1 || true)
test -n "$UP_STUB_FILE" || { echo "FAIL: no .pionstub with call_field"; ls -la "$CAS_STUB"/sig/; exit 1; }
# Touch app only so `up` is loaded from its cached `.pionstub` on hot rebuild
printf '\n// hot-stub-rebuild\n' >> "$WS_STUB/app/src/main.pion"
PION_CACHE_DIR="$CAS_STUB" "$PIONC" build --jobs 1 -o "$TMP_DIR/stub_hot" "$WS_STUB/app"
STUB_HOT_OUT="$("$TMP_DIR/stub_hot")"
echo "Contract A.13 hot=$STUB_HOT_OUT"
test "$STUB_COLD_OUT" = "$(printf 'field=6 nl=10,esc=27,sq=39,bs=92,ds=27,ss=27,u=中文😀,ui=前\033[0m中文😀后 loop=57 wrap=86 priv=15')"
test "$STUB_COLD_OUT" = "$STUB_HOT_OUT"
echo "Contract A.13 (cold vs hot .pionstub fidelity: ECall(EField), escapes, SForIn, SLetTuple, generic method & impl): OK"

}

# C.10, C.10b, C.10c, D.2, and D.3 build their own workspaces and share no CAS with workspace_cases.
c10_and_d23_cases() {
# C.10: `pionc test` parallel DAG + 0-test package skip (--jobs 1 vs --jobs 4 CAS & test parity,
# comment/string/interp/raw-string false-positive immunity, inline test + _test.pion + raw test name,
# and unskipped leaf package error detection)
WS_TP="$TMP_DIR/ws_test_par"
mkdir -p "$WS_TP/tbase/src" "$WS_TP/tleft/src" "$WS_TP/tright/src" "$WS_TP/tapp/src"
wf > "$WS_TP/tbase/pion.toml" <<'EOF'
[package]
name = "tbase"
version = "0.1.0"
EOF
wf > "$WS_TP/tbase/src/lib.pion" <<'EOF'
// test "commented_out" { panic() }
fn priv_noise(a : Array[Int]) -> Int { a.length() }
pub fn base_val() -> Int {
  let s1 = "test \"in_string\" { panic() }"
  let k = 1
  let s2 = "pre \{ "test \"in_interp\" \{k}" } post"
  let s3 =
    #|test "in_raw_string" { panic() }
  let c = 't'
  let _ = priv_noise([s1.length(), s2.length(), s3.length(), c.to_int()])
  21
}
pub fn tpad1() -> Int { 1 }
pub fn tpad2() -> Int { 2 }
pub fn tpad3() -> Int { 3 }
pub fn tpad4() -> Int { 4 }
EOF
wf > "$WS_TP/tleft/pion.toml" <<'EOF'
[package]
name = "tleft"
version = "0.1.0"
[dependencies]
tbase = { path = "../tbase" }
EOF
wf > "$WS_TP/tleft/src/lib.pion" <<'EOF'
import "tbase"
pub fn left_val() -> Int { tbase::base_val() + 1 }
test "left_inline_ok" {
  if left_val() != 22 { panic() }
}
EOF
wf > "$WS_TP/tright/pion.toml" <<'EOF'
[package]
name = "tright"
version = "0.1.0"
[dependencies]
tbase = { path = "../tbase" }
EOF
wf > "$WS_TP/tright/src/lib.pion" <<'EOF'
import "tbase"
pub fn right_val() -> Int { tbase::base_val() + 2 }
EOF
wf > "$WS_TP/tright/src/right_test.pion" <<'EOF'
test "right_file_ok" {
  if right_val() != 23 { panic() }
}
EOF
wf > "$WS_TP/tapp/pion.toml" <<'EOF'
[package]
name = "tapp_par"
version = "0.1.0"
[dependencies]
tleft = { path = "../tleft" }
tright = { path = "../tright" }
EOF
wf > "$WS_TP/tapp/src/lib.pion" <<'EOF'
import "tleft"
import "tright"
pub fn total() -> Int { tleft::left_val() + tright::right_val() }
test
  // comment before raw test name
  #|app_raw_name_ok
{
  if total() != 45 { panic() }
}
EOF
CAS_C10_1="$TMP_DIR/cas_c10_j1"
CAS_C10_4="$TMP_DIR/cas_c10_j4"
mkdir -p "$CAS_C10_1" "$CAS_C10_4"
e2e_seed_ccver "$CAS_C10_1"
e2e_seed_ccver "$CAS_C10_4"
T10_J1="$(PION_CACHE_DIR="$CAS_C10_1" "$PIONC" test --deps --release --json --jobs 1 "$WS_TP/tapp")"
T10_J4="$(PION_CACHE_DIR="$CAS_C10_4" "$PIONC" test --deps --release --json --jobs 4 "$WS_TP/tapp")"
printf '%s' "$T10_J1" | grep -q '"ok":true'
printf '%s' "$T10_J4" | grep -q '"ok":true'
printf '%s' "$T10_J1" | grep -q '"passed":3'
printf '%s' "$T10_J4" | grep -q '"passed":3'
printf '%s' "$T10_J4" | grep -q 'left_inline_ok'
printf '%s' "$T10_J4" | grep -q 'right_file_ok'
printf '%s' "$T10_J4" | grep -q 'app_raw_name_ok'
assert_ssa_empty "C.10-test-j1" "$CAS_C10_1"
assert_ssa_empty "C.10-test-j4" "$CAS_C10_4"
assert_cas_parity "C.10-pionc-test-dag-parity" "$CAS_C10_1" "$CAS_C10_4"

# Leaf 0-test package with a type error must NOT be skipped by 0-test optimization
WS_TERR="$TMP_DIR/ws_test_leaf_err"
mkdir -p "$WS_TERR/leaf/src"
wf > "$WS_TERR/leaf/pion.toml" <<'EOF'
[package]
name = "leaf_err"
version = "0.1.0"
EOF
wf > "$WS_TERR/leaf/src/lib.pion" <<'EOF'
pub fn bad() -> Int { "not_int" }
EOF
CAS_C10_ERR="$TMP_DIR/cas_c10_err"
mkdir -p "$CAS_C10_ERR"
e2e_seed_ccver "$CAS_C10_ERR"
if PION_CACHE_DIR="$CAS_C10_ERR" "$PIONC" test --release --json --jobs 4 "$WS_TERR/leaf" >/dev/null 2>&1; then
  echo "FAIL [C.10]: expected 0-test leaf package type error to fail pionc test" >&2
  exit 1
fi

# C.10b: Minimal private stub diagnostic parity across check, cold/hot build, and test --jobs 1/4
WS_PRIV="$TMP_DIR/ws_priv_diag"
mkdir -p "$WS_PRIV/pdep/src" "$WS_PRIV/pwarm/src" "$WS_PRIV/papp/src"
wf > "$WS_PRIV/pdep/pion.toml" <<'EOF'
[package]
name = "pdep"
version = "0.1.0"
EOF
wf > "$WS_PRIV/pdep/src/lib.pion" <<'EOF'
pub struct Box { v : Int }
fn helper(xs : Array[Int], k : Int) -> Int { xs.length() + k }
fn Box::secret(self : Box, k : Int) -> Int { self.v + k }
let TABLE : Array[Int] = [1, 2, 3]
pub fn p1() -> Int { 1 }
pub fn p2() -> Int { 2 }
pub fn p3() -> Int { 3 }
pub fn p4() -> Int { 4 }
EOF
wf > "$WS_PRIV/pwarm/pion.toml" <<'EOF'
[package]
name = "pwarm"
version = "0.1.0"
[dependencies]
pdep = { path = "../pdep" }
EOF
wf > "$WS_PRIV/pwarm/src/main.pion" <<'EOF'
import "pdep"
pub fn main() -> Int { pdep::p1() }
EOF
wf > "$WS_PRIV/papp/pion.toml" <<'EOF'
[package]
name = "papp"
version = "0.1.0"
[dependencies]
pdep = { path = "../pdep" }
EOF
wf > "$WS_PRIV/papp/src/main.pion" <<'EOF'
import "pdep"
pub fn main() -> Int {
  let b = pdep::Box::{ v: 1 }
  let n : Int = pdep::helper([1], 2)
  let m : Int = b.secret(3) + 1
  let t : Int = pdep::TABLE.length()
  n + m + t
}
EOF
CAS_PRIV_COLD="$TMP_DIR/cas_priv_cold"
CAS_PRIV_HOT="$TMP_DIR/cas_priv_hot"
CAS_PRIV_T1="$TMP_DIR/cas_priv_t1"
CAS_PRIV_T4="$TMP_DIR/cas_priv_t4"
mkdir -p "$CAS_PRIV_COLD" "$CAS_PRIV_HOT" "$CAS_PRIV_T1" "$CAS_PRIV_T4"
e2e_seed_ccver "$CAS_PRIV_COLD"
e2e_seed_ccver "$CAS_PRIV_HOT"
e2e_seed_ccver "$CAS_PRIV_T1"
e2e_seed_ccver "$CAS_PRIV_T4"
# Warm pdep into CAS_PRIV_HOT first so papp build hits pdep's .pionstub
PION_CACHE_DIR="$CAS_PRIV_HOT" "$PIONC" build --release -o "$TMP_DIR/pwarm_bin" "$WS_PRIV/pwarm" >/dev/null
test "$(ls "$CAS_PRIV_HOT"/sig/*.pionstub 2>/dev/null | wc -l)" -ge 1
D_CHK="$(PION_CACHE_DIR="$CAS_PRIV_COLD" "$PIONC" check --json "$WS_PRIV/papp" 2>&1 || true)"
D_BLD_COLD="$(PION_CACHE_DIR="$TMP_DIR/cas_priv_bcold" "$PIONC" build --release --jobs 1 -o "$TMP_DIR/papp_bc" "$WS_PRIV/papp" 2>&1 || true)"
D_BLD_HOT="$(PION_CACHE_DIR="$CAS_PRIV_HOT" PION_WS_PAR_MIN_PKG_BYTES=0 "$PIONC" build --release --jobs 4 -o "$TMP_DIR/papp_bh" "$WS_PRIV/papp" 2>&1 || true)"
D_TST_1="$(PION_CACHE_DIR="$CAS_PRIV_T1" "$PIONC" test --release --jobs 1 --json "$WS_PRIV/papp" 2>&1 || true)"
D_TST_4="$(PION_CACHE_DIR="$CAS_PRIV_T4" PION_WS_PAR_MIN_PKG_BYTES=0 "$PIONC" test --release --jobs 4 --json "$WS_PRIV/papp" 2>&1 || true)"
python3 -S - "$D_CHK" "$D_BLD_COLD" "$D_BLD_HOT" "$D_TST_1" "$D_TST_4" <<'PY'
import json, sys
names = ["check", "build_cold", "build_hot", "test_j1", "test_j4"]
sigs = []
for name, raw in zip(names, sys.argv[1:]):
    s = raw.strip()
    idxs = [i for i in (s.find("{"), s.find("[")) if i != -1]
    assert idxs, (name, raw)
    obj = json.loads(s[min(idxs):])
    diags = obj["diagnostics"] if isinstance(obj, dict) else obj
    codes = [d["code"] for d in diags]
    assert len(diags) == 3 and codes == ["E_PRIVATE_SYMBOL"] * 3, (name, codes, diags)
    for d in diags:
        for e in d.get("edits", []):
            assert not e.get("file", "").endswith(".pionstub"), (name, e)
    sigs.append([(d["code"], d["message"], d["line"], d["col"]) for d in diags])
for name, sig in zip(names[1:], sigs[1:]):
    assert sig == sigs[0], (name, sig, sigs[0])
PY

# C.10c: Worker with skipped ancestor FILE lines must deterministically fall back to parent
# (exit 86) when a cached ancestor .pionstub fails to typecheck, rather than silently loading
# an empty package and emitting bogus E_UNKNOWN_SYMBOL diagnostics (both `build` and `test`).
mkdir -p "$WS_TP/tbin/src"
wf > "$WS_TP/tbin/pion.toml" <<'EOF'
[package]
name = "tbin_par"
version = "0.1.0"
[dependencies]
tleft = { path = "../tleft" }
tright = { path = "../tright" }
EOF
wf > "$WS_TP/tbin/src/main.pion" <<'EOF'
import "tleft"
import "tright"
pub fn main() -> Int {
  let v = tleft::left_val() + tright::right_val()
  if v != 45 { panic() }
  0
}
EOF
CAS_POISON="$TMP_DIR/cas_poison"
mkdir -p "$CAS_POISON"
e2e_seed_ccver "$CAS_POISON"
PION_CACHE_DIR="$CAS_POISON" "$PIONC" test --release --jobs 1 "$WS_TP/tleft" >/dev/null
POISON_CNT=0
for sf in "$CAS_POISON"/sig/*.pionstub; do
  if [ -f "$sf" ] && grep -q 'base_val' "$sf"; then
    printf 'pub fn broken() -> NonExistentStubType { panic() }\n' > "$sf"
    POISON_CNT=$((POISON_CNT + 1))
  fi
done
test "$POISON_CNT" -ge 1
CAS_POISON_TEST="$TMP_DIR/cas_poison_test"
cp -a "$CAS_POISON" "$CAS_POISON_TEST"
PION_CACHE_DIR="$CAS_POISON" PION_WS_PAR_MIN_PKG_BYTES=0 "$PIONC" build --release --jobs 4 -o "$TMP_DIR/tbin_poison" "$WS_TP/tbin"
"$TMP_DIR/tbin_poison"
T_POISON="$(PION_CACHE_DIR="$CAS_POISON_TEST" PION_WS_PAR_MIN_PKG_BYTES=0 "$PIONC" test --deps --release --json --jobs 4 "$WS_TP/tapp")"
printf '%s' "$T_POISON" | grep -q '"ok":true'
printf '%s' "$T_POISON" | grep -q '"passed":3'

echo "Contract C.10 (test-dag/priv-diag/stub-fallback parity + orphan reap): OK"

# --- Contract D.2 & D.3: Overlapped background QBE workers (test parity + error cleanup) ---
CAS_QOV_T1="$TMP_DIR/cas_qov_t1"
CAS_QOV_T4="$TMP_DIR/cas_qov_t4"
mkdir -p "$CAS_QOV_T1" "$CAS_QOV_T4"
e2e_seed_ccver "$CAS_QOV_T1"
e2e_seed_ccver "$CAS_QOV_T4"
T_QOV1="$(PION_CACHE_DIR="$CAS_QOV_T1" "$PIONC" test --deps --release --json --jobs 1 "$WS_TP/tapp")"
T_QOV4="$(PION_CACHE_DIR="$CAS_QOV_T4" PION_WS_QBE_OVERLAP_MIN_BYTES=1 "$PIONC" test --deps --release --json --jobs 4 "$WS_TP/tapp")"
printf '%s' "$T_QOV1" | grep -q '"ok":true'
printf '%s' "$T_QOV4" | grep -q '"ok":true'
assert_cas_parity "D.2-qbe-overlap-test" "$CAS_QOV_T1" "$CAS_QOV_T4"

# Downstream compile error with overlapped QBE enabled must publish zero `.o` files:
# `ok_dep` compiles (its QBE may overlap), `bad_app` has a type error. The failure
# must be that type error, not a missing workspace.
WS_QOV_ERR="$TMP_DIR/ws_qov_err"
mkdir -p "$WS_QOV_ERR/ok_dep/src" "$WS_QOV_ERR/bad_app/src"
wf > "$WS_QOV_ERR/ok_dep/pion.toml" <<'EOF'
[package]
name = "ok_dep"
version = "0.1.0"
EOF
wf > "$WS_QOV_ERR/ok_dep/src/lib.pion" <<'EOF'
pub fn ok_val(x : Int) -> Int { x + 1 }
EOF
wf > "$WS_QOV_ERR/bad_app/pion.toml" <<'EOF'
[package]
name = "bad_app"
version = "0.1.0"
[dependencies]
ok_dep = { path = "../ok_dep" }
EOF
wf > "$WS_QOV_ERR/bad_app/src/main.pion" <<'EOF'
import "ok_dep"
pub fn main(w : World) -> Int {
  let _ : String = ok_dep::ok_val(1)
  0
}
EOF
CAS_QOV_ERR="$TMP_DIR/cas_qov_err"
mkdir -p "$CAS_QOV_ERR"
e2e_seed_ccver "$CAS_QOV_ERR"
if QOV_ERR_OUT=$(PION_CACHE_DIR="$CAS_QOV_ERR" PION_WS_QBE_OVERLAP_MIN_BYTES=1 "$PIONC" build --release --jobs 4 -o "$TMP_DIR/qov_err" "$WS_QOV_ERR/bad_app" 2>&1); then
  echo "ERROR: Contract D.3 expected compile error" >&2
  exit 1
fi
printf '%s' "$QOV_ERR_OUT" | grep -q '"code":"E_TYPE_MISMATCH"' || { echo "FAIL [D.3]: not the expected type error: $QOV_ERR_OUT" >&2; exit 1; }
test "$(find "$CAS_QOV_ERR/obj" -maxdepth 1 -type f 2>/dev/null | wc -l | tr -d ' ')" = "0"
}

# D.5 through D.8 build their own workspaces and share no CAS or FIFOs
# with the earlier concurrency tests.
hermetic_cases() {
# Contract D.5: Cold-CAS vs Warm-CAS byte-identical determinism after a dependency-graph edit.
# Building `base` (app -> ulib, extra) warms `ulib` (.pionstub hit) before building `head`
# (app -> ulib only); `head` built on the warm CAS must be byte-identical to `head` built on
# a clean cold CAS (both native and wasm32).
HERM_WS="$TMP_DIR/ws_hermetic_cas"
mkdir -p "$HERM_WS/ulib/src" "$HERM_WS/extra/src" "$HERM_WS/app/src"
wf > "$HERM_WS/pion.toml" <<'EOF'
[workspace]
members = ["ulib", "extra", "app"]
EOF
wf > "$HERM_WS/ulib/pion.toml" <<'EOF'
[package]
name = "ulib"
version = "0.1.0"
EOF
wf > "$HERM_WS/ulib/src/lib.pion" <<'EOF'
pub struct Pod2 { x : Int, y : Int }
pub struct Boxed { tag : Int, label : String }
pub fn read_pod(p : Pod2) -> Int {
  let mut a = p.x + p.y
  let mut i = 0
  while i < 4 { a = a + (p.x ^ i); i = i + 1 }
  a
}
pub fn read_view(v : StrView) -> Int {
  let mut n = v.length()
  let mut i = 0
  while i < 4 { n = n + i * 3 + 1; i = i + 1 }
  n
}
pub fn touch_box(b : Boxed) -> Int {
  let mut s = b.tag + b.label.length()
  let mut i = 0
  while i < 4 { s = s + (b.tag ^ i); i = i + 1 }
  s
}
pub fn pure_scalar(x : Int) -> Int {
  let mut s = x
  let mut i = 0
  while i < 4 { s = s * 3 + i; i = i + 1 }
  s
}
pub fn generic_check[T](opt : Option[T], arr : Array[Boxed], k : Int) -> T {
  let mut i = 0
  let mut acc = 0
  while i < arr.length() {
    acc = acc + pure_scalar(arr[i].tag + k)
    i = i + 1
  }
  if acc < -1000000 { panic("unreachable") }
  match opt {
    Some(v) => v
    None => panic("missing")
  }
}
pub fn one_line_int[T](t : T) -> Int { let f = 3; let b = []; b.push(f); b[0] }
pub fn one_line_dbl[T](t : T) -> Double { let a = []; a.push(5.5); a[0] }
EOF
wf > "$HERM_WS/extra/pion.toml" <<'EOF'
[package]
name = "extra"
version = "0.1.0"
EOF
wf > "$HERM_WS/extra/src/lib.pion" <<'EOF'
pub fn unused_dep() -> Int { 7 }
EOF
wf > "$HERM_WS/app/src/main.pion" <<'EOF'
import "ulib"
pub fn main(world : World) -> Int {
  let items = [ulib::Boxed::{ tag: 3, label: "ab" }, ulib::Boxed::{ tag: 5, label: "cde" }]
  let s = "hello_hermetic"
  let mut total = 0
  let mut i = 0
  while i < items.length() {
    let b = items[i]
    total = total + ulib::touch_box(b)
    total = total + ulib::read_pod(ulib::Pod2::{ x: b.tag, y: i })
    total = total + ulib::read_view(s.as_view())
    i = i + 1
  }
  let args = args_get(world)
  if args.length() > 1 && args[1] == "panic" {
    let none_opt : Option[Int] = None
    let _ = ulib::generic_check(none_opt, items, 2)
  }
  let res = ulib::generic_check(Some(total), items, 2)
  let oi = ulib::one_line_int(res)
  let od = ulib::one_line_dbl(res)
  io_println(world, (res + oi + (od as Int)).to_string())
  0
}
EOF
wf > "$HERM_WS/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
ulib = { path = "../ulib" }
EOF
CAS_HERM_COLD="$TMP_DIR/cas_herm_cold"
CAS_HERM_WARM="$TMP_DIR/cas_herm_warm"
CAS_PROF_COLD="$TMP_DIR/cas_prof_cold"
CAS_PROF_WARM="$TMP_DIR/cas_prof_warm"
mkdir -p "$CAS_HERM_COLD" "$CAS_HERM_WARM" "$CAS_PROF_COLD" "$CAS_PROF_WARM" "$TMP_DIR/d5_cold" "$TMP_DIR/d5_base" "$TMP_DIR/d5_warm" "$TMP_DIR/d5_shift_cold" "$TMP_DIR/d5_shift_warm"
e2e_seed_ccver "$CAS_HERM_COLD"
e2e_seed_ccver "$CAS_HERM_WARM"
e2e_seed_ccver "$CAS_PROF_COLD"
e2e_seed_ccver "$CAS_PROF_WARM"
PION_CACHE_DIR="$CAS_HERM_COLD" PION_NO_WASM_OPT=1 \
  "$PIONC" build --release --jobs 2 --target wasm32 "$HERM_WS/app" -o "$TMP_DIR/d5_cold/app.wasm" >/dev/null
PION_CACHE_DIR="$CAS_HERM_COLD" \
  "$PIONC" build --release --jobs 2 "$HERM_WS/app" -o "$TMP_DIR/d5_cold/app" >/dev/null
(cd "$HERM_WS/ulib" && env -u PION_RT_LIB PION_CACHE_DIR="$CAS_PROF_COLD" \
  "$PIONC" build --profile=alloc --jobs 2 "$HERM_WS/app" -o "$TMP_DIR/d5_cold/prof_app" >/dev/null)

# Now warm CAS with `base` (extra present in [dependencies]), then switch back to `head`
wf > "$HERM_WS/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
ulib = { path = "../ulib" }
extra = { path = "../extra" }
EOF
PION_CACHE_DIR="$CAS_HERM_WARM" PION_NO_WASM_OPT=1 \
  "$PIONC" build --release --jobs 2 --target wasm32 "$HERM_WS/app" -o "$TMP_DIR/d5_base/app.wasm" >/dev/null
PION_CACHE_DIR="$CAS_HERM_WARM" \
  "$PIONC" build --release --jobs 2 "$HERM_WS/app" -o "$TMP_DIR/d5_base/app" >/dev/null
(cd "$HERM_WS/ulib" && env -u PION_RT_LIB PION_CACHE_DIR="$CAS_PROF_WARM" \
  "$PIONC" build --profile=alloc --jobs 2 "$HERM_WS/app" -o "$TMP_DIR/d5_base/prof_app" >/dev/null)

wf > "$HERM_WS/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
ulib = { path = "../ulib" }
EOF
PION_CACHE_DIR="$CAS_HERM_WARM" PION_NO_WASM_OPT=1 \
  "$PIONC" build --release --jobs 2 --target wasm32 "$HERM_WS/app" -o "$TMP_DIR/d5_warm/app.wasm" >/dev/null
PION_CACHE_DIR="$CAS_HERM_WARM" \
  "$PIONC" build --release --jobs 2 "$HERM_WS/app" -o "$TMP_DIR/d5_warm/app" >/dev/null
(cd "$HERM_WS/ulib" && env -u PION_RT_LIB PION_CACHE_DIR="$CAS_PROF_WARM" \
  "$PIONC" build --profile=alloc --jobs 2 "$HERM_WS/app" -o "$TMP_DIR/d5_warm/prof_app" >/dev/null)

if ! cmp -s "$TMP_DIR/d5_cold/app.wasm" "$TMP_DIR/d5_warm/app.wasm"; then
  echo "FAIL [D.5-xpkg-cas-hermetic-wasm]: warm-CAS wasm32 diverged from cold-CAS wasm32" >&2
  ls -l "$TMP_DIR/d5_cold/app.wasm" "$TMP_DIR/d5_warm/app.wasm" >&2
  exit 1
fi
if ! cmp -s "$TMP_DIR/d5_cold/app" "$TMP_DIR/d5_warm/app"; then
  echo "FAIL [D.5-xpkg-cas-hermetic-native]: warm-CAS native binary diverged from cold-CAS native binary" >&2
  ls -l "$TMP_DIR/d5_cold/app" "$TMP_DIR/d5_warm/app" >&2
  exit 1
fi
# Verify cross-package generic panics preserve exact sanitized file:line (`SPEC.md:46`) on BOTH cold & warm
WANT_PANIC_LINE=$(grep -n 'panic("missing")' "$HERM_WS/ulib/src/lib.pion" | head -n 1 | cut -d: -f1)
WANT_DECL_LINE=$(grep -n 'pub fn generic_check' "$HERM_WS/ulib/src/lib.pion" | head -n 1 | cut -d: -f1)
set +e
D5_COLD_PANIC=$("$TMP_DIR/d5_cold/app" panic 2>&1)
D5_WARM_PANIC=$("$TMP_DIR/d5_warm/app" panic 2>&1)
set -e
if [ "$D5_COLD_PANIC" != "$D5_WARM_PANIC" ] || ! printf '%s' "$D5_WARM_PANIC" | grep -q "ulib/src/lib.pion:${WANT_PANIC_LINE}:"; then
  echo "FAIL [D.5-xpkg-panic-loc]: expected ulib/src/lib.pion:${WANT_PANIC_LINE}: cold='$D5_COLD_PANIC' warm='$D5_WARM_PANIC'" >&2
  exit 1
fi
D5_COLD_RUN=$("$TMP_DIR/d5_cold/app")
D5_WARM_RUN=$("$TMP_DIR/d5_warm/app")
if [ "$D5_COLD_RUN" != "$D5_WARM_RUN" ]; then
  echo "FAIL [D.5-xpkg-run-parity]: cold='$D5_COLD_RUN' warm='$D5_WARM_RUN'" >&2
  exit 1
fi
if command -v node >/dev/null 2>&1; then
  set +e
  D5_WASM_PANIC=$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/d5_warm/app.wasm" panic 2>&1)
  set -e
  if ! printf '%s' "$D5_WASM_PANIC" | grep -q "ulib/src/lib.pion:${WANT_PANIC_LINE}:"; then
    echo "FAIL [D.5-xpkg-wasm-panic-loc]: expected ulib/src/lib.pion:${WANT_PANIC_LINE}: got '$D5_WASM_PANIC'" >&2
    exit 1
  fi
fi
# Verify profiler `.syms` sidecar matches cold == warm for cross-pkg generic mono (no `.pionstub` leak)
D5_COLD_SYM=$(grep 'generic_check__mono_Int' "$TMP_DIR/d5_cold/prof_app.syms" || true)
D5_WARM_SYM=$(grep 'generic_check__mono_Int' "$TMP_DIR/d5_warm/prof_app.syms" || true)
if [ -z "$D5_COLD_SYM" ] || [ "$D5_COLD_SYM" != "$D5_WARM_SYM" ] || ! printf '%s' "$D5_WARM_SYM" | grep -q "ulib/src/lib.pion	${WANT_DECL_LINE}$"; then
  echo "FAIL [D.5-xpkg-syms-loc]: cold='$D5_COLD_SYM' warm='$D5_WARM_SYM' want line=${WANT_DECL_LINE}" >&2
  exit 1
fi
# Shift `ulib/src/lib.pion` down by 4 lines: warm CAS must invalidate via `.pionstub` and match fresh cold CAS
printf '\n\n\n\n' | cat - "$HERM_WS/ulib/src/lib.pion" > "$HERM_WS/ulib/src/lib.pion.shifted"
mv "$HERM_WS/ulib/src/lib.pion.shifted" "$HERM_WS/ulib/src/lib.pion"
CAS_HERM_SHIFT_COLD="$TMP_DIR/cas_herm_shift_cold"
mkdir -p "$CAS_HERM_SHIFT_COLD"
e2e_seed_ccver "$CAS_HERM_SHIFT_COLD"
PION_CACHE_DIR="$CAS_HERM_SHIFT_COLD" "$PIONC" build --release --jobs 2 "$HERM_WS/app" -o "$TMP_DIR/d5_shift_cold/app" >/dev/null
PION_CACHE_DIR="$CAS_HERM_WARM" "$PIONC" build --release --jobs 2 "$HERM_WS/app" -o "$TMP_DIR/d5_shift_warm/app" >/dev/null
SHIFT_LINE=$((WANT_PANIC_LINE + 4))
set +e
D5_SHIFT_PANIC=$("$TMP_DIR/d5_shift_warm/app" panic 2>&1)
set -e
if ! cmp -s "$TMP_DIR/d5_shift_cold/app" "$TMP_DIR/d5_shift_warm/app" || ! printf '%s' "$D5_SHIFT_PANIC" | grep -q "ulib/src/lib.pion:${SHIFT_LINE}:"; then
  echo "FAIL [D.5-xpkg-shift-loc]: expected ulib/src/lib.pion:${SHIFT_LINE}: got '$D5_SHIFT_PANIC'" >&2
  exit 1
fi
# Empty-stub generic-only dependency file rename must invalidate downstream CAS
RENAME_WS="$TMP_DIR/ws_empty_stub_rename"
mkdir -p "$RENAME_WS/tiny/src" "$RENAME_WS/app/src" "$TMP_DIR/d5_ren_cold" "$TMP_DIR/d5_ren_warm"
wf > "$RENAME_WS/pion.toml" <<'EOF'
[workspace]
members = ["tiny", "app"]
EOF
wf > "$RENAME_WS/tiny/pion.toml" <<'EOF'
[package]
name = "tiny"
version = "0.1.0"
EOF
wf > "$RENAME_WS/tiny/src/old.pion" <<'EOF'
pub fn get[T](opt : Option[T]) -> T { match opt { Some(v) => v, None => panic("missing") } }
EOF
wf > "$RENAME_WS/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
tiny = { path = "../tiny" }
EOF
wf > "$RENAME_WS/app/src/main.pion" <<'EOF'
import "tiny"
pub fn main(world : World) -> Int {
  let _ = world
  let none_opt : Option[Int] = None
  tiny::get(none_opt)
}
EOF
CAS_REN_WARM="$TMP_DIR/cas_ren_warm"
CAS_REN_COLD="$TMP_DIR/cas_ren_cold"
mkdir -p "$CAS_REN_WARM" "$CAS_REN_COLD"
e2e_seed_ccver "$CAS_REN_WARM"
e2e_seed_ccver "$CAS_REN_COLD"
PION_CACHE_DIR="$CAS_REN_WARM" "$PIONC" build --release --jobs 2 "$RENAME_WS/app" -o "$TMP_DIR/d5_ren_warm/app" >/dev/null
mv "$RENAME_WS/tiny/src/old.pion" "$RENAME_WS/tiny/src/new.pion"
PION_CACHE_DIR="$CAS_REN_WARM" "$PIONC" build --release --jobs 2 "$RENAME_WS/app" -o "$TMP_DIR/d5_ren_warm/app" >/dev/null
PION_CACHE_DIR="$CAS_REN_COLD" "$PIONC" build --release --jobs 2 "$RENAME_WS/app" -o "$TMP_DIR/d5_ren_cold/app" >/dev/null
set +e
D5_REN_COLD_PANIC=$("$TMP_DIR/d5_ren_cold/app" 2>&1)
D5_REN_WARM_PANIC=$("$TMP_DIR/d5_ren_warm/app" 2>&1)
set -e
if ! cmp -s "$TMP_DIR/d5_ren_cold/app" "$TMP_DIR/d5_ren_warm/app" || [ "$D5_REN_COLD_PANIC" != "$D5_REN_WARM_PANIC" ] || ! printf '%s' "$D5_REN_WARM_PANIC" | grep -q "tiny/src/new.pion:1:"; then
  echo "FAIL [D.5-empty-stub-rename]: expected tiny/src/new.pion:1: cold='$D5_REN_COLD_PANIC' warm='$D5_REN_WARM_PANIC'" >&2
  exit 1
fi

# D.6: Canonical lexicographic topological order for `init_consts` & cross-root CAS parity
#      (shared CAS warmed by root `pionc test --release` vs fresh empty CAS vs reordered `[dependencies]`,
#       plus Native `is_entry` vs `is_lib_only` CAS key isolation when a package with `fn main()` is also a dep)
TOPO_WS="$TMP_DIR/ws_canonical_topo"
mkdir -p "$TOPO_WS/dmath/src" "$TOPO_WS/zip/src" "$TOPO_WS/pixels/src" "$TOPO_WS/paint/src" \
  "$TOPO_WS/signals/src" "$TOPO_WS/text/src" "$TOPO_WS/flex/src" "$TOPO_WS/host/src" \
  "$TOPO_WS/view/src" "$TOPO_WS/app/src" "$TOPO_WS/extra_wrap/src" "$TOPO_WS/zzz_dev_helper/src"
wf > "$TOPO_WS/pion.toml" <<'EOF'
[workspace]
members = ["zip", "text", "signals", "flex", "dmath", "pixels", "paint", "view", "host", "app", "extra_wrap", "zzz_dev_helper"]
EOF
wf > "$TOPO_WS/zzz_dev_helper/pion.toml" <<'EOF'
[package]
name = "zzz_dev_helper"
version = "0.1.0"
EOF
wf > "$TOPO_WS/zzz_dev_helper/src/lib.pion" <<'EOF'
pub fn dev_ok() -> Int { 1 }
EOF
for p in dmath zip signals flex; do
  if [ "$p" = "dmath" ]; then
    # Add a `[dev-dependencies]` edge pointing outside `host`/`app`'s production closure
    # (`zzz_dev_helper` sorts after `zip`/`flex`/`signals`), verifying `pionc test` dev
    # edges never perturb production `init_consts` order in shared CAS `.o` files.
    wf > "$TOPO_WS/$p/pion.toml" <<'EOF'
[package]
name = "dmath"
version = "0.1.0"
[dev-dependencies]
zzz_dev_helper = { path = "../zzz_dev_helper" }
EOF
    wf > "$TOPO_WS/$p/src/lib.pion" <<'EOF'
pub let TAG_dmath : String = "dmath" + "_c"
pub fn val_dmath() -> Int { TAG_dmath.length() }
EOF
    wf > "$TOPO_WS/$p/src/dmath_test.pion" <<'EOF'
import "zzz_dev_helper"
test "t_dmath" { if val_dmath() + zzz_dev_helper::dev_ok() <= 0 { panic("bad") } }
EOF
  else
    wf > "$TOPO_WS/$p/pion.toml" <<EOF
[package]
name = "$p"
version = "0.1.0"
EOF
    wf > "$TOPO_WS/$p/src/lib.pion" <<EOF
pub let TAG_$p : String = "$p" + "_c"
pub fn val_$p() -> Int { TAG_$p.length() }
test "t_$p" { if val_$p() <= 0 { panic("bad") } }
EOF
  fi
done
for p in pixels text; do
  wf > "$TOPO_WS/$p/pion.toml" <<EOF
[package]
name = "$p"
version = "0.1.0"
[dependencies]
dmath = { path = "../dmath" }
EOF
  wf > "$TOPO_WS/$p/src/lib.pion" <<EOF
import "dmath"
pub let TAG_$p : String = dmath::TAG_dmath + "_$p"
pub fn val_$p() -> Int { TAG_$p.length() }
test "t_$p" { if val_$p() <= 0 { panic("bad") } }
EOF
done
wf > "$TOPO_WS/paint/pion.toml" <<'EOF'
[package]
name = "paint"
version = "0.1.0"
[dependencies]
pixels = { path = "../pixels" }
dmath = { path = "../dmath" }
EOF
wf > "$TOPO_WS/paint/src/lib.pion" <<'EOF'
import "pixels"
import "dmath"
pub let TAG_paint : String = pixels::TAG_pixels + dmath::TAG_dmath
pub fn val_paint() -> Int { TAG_paint.length() }
test "t_paint" { if val_paint() <= 0 { panic("bad") } }
EOF
wf > "$TOPO_WS/host/pion.toml" <<'EOF'
[package]
name = "host"
version = "0.1.0"
[dependencies]
paint = { path = "../paint" }
pixels = { path = "../pixels" }
text = { path = "../text" }
dmath = { path = "../dmath" }
zip = { path = "../zip" }
EOF
wf > "$TOPO_WS/host/src/lib.pion" <<'EOF'
import "paint"
import "pixels"
import "text"
import "dmath"
import "zip"
pub let TAG_host : String = paint::TAG_paint + pixels::TAG_pixels + text::TAG_text + dmath::TAG_dmath + zip::TAG_zip
pub fn val_host() -> Int { TAG_host.length() }
test "t_host" { if val_host() <= 0 { panic("bad") } }
EOF
wf > "$TOPO_WS/view/pion.toml" <<'EOF'
[package]
name = "view"
version = "0.1.0"
[dependencies]
flex = { path = "../flex" }
signals = { path = "../signals" }
paint = { path = "../paint" }
EOF
wf > "$TOPO_WS/view/src/lib.pion" <<'EOF'
import "flex"
import "signals"
import "paint"
pub let TAG_view : String = flex::TAG_flex + signals::TAG_signals + paint::TAG_paint
pub fn val_view() -> Int { TAG_view.length() }
test "t_view" { if val_view() <= 0 { panic("bad") } }
EOF
wf > "$TOPO_WS/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"
[dependencies]
host = { path = "../host" }
signals = { path = "../signals" }
view = { path = "../view" }
EOF
wf > "$TOPO_WS/app/src/main.pion" <<'EOF'
import "host"
import "signals"
import "view"
pub fn helper_from_app() -> Int { host::val_host() + signals::val_signals() + view::val_view() }
pub fn main(world : World) -> Unit {
  io_println(world, helper_from_app().to_string())
}
EOF
# `extra_wrap` depends on `app` (which has `fn main()`) so workspace `pionc test --release`
# compiles `app` as a library (`is_entry=false`) into the shared CAS before `pionc build app`!
wf > "$TOPO_WS/extra_wrap/pion.toml" <<'EOF'
[package]
name = "extra_wrap"
version = "0.1.0"
[dependencies]
app = { path = "../app" }
EOF
wf > "$TOPO_WS/extra_wrap/src/lib.pion" <<'EOF'
import "app"
test "t_extra_wrap" { if app::helper_from_app() <= 0 { panic("bad") } }
EOF

CAS_D6_SHARED="$TMP_DIR/cas_d6_shared"
CAS_D6_EMPTY="$TMP_DIR/cas_d6_empty"
CAS_D6_REORD="$TMP_DIR/cas_d6_reord"
mkdir -p "$CAS_D6_SHARED" "$CAS_D6_EMPTY" "$CAS_D6_REORD" \
  "$TMP_DIR/d6_shared" "$TMP_DIR/d6_empty" "$TMP_DIR/d6_reord" "$TMP_DIR/d6_out"
e2e_seed_ccver "$CAS_D6_SHARED"
e2e_seed_ccver "$CAS_D6_EMPTY"
e2e_seed_ccver "$CAS_D6_REORD"

# 1. Warm shared CAS via root `pionc test --release` (compiles deps + `app` as lib with workspace member order)
PION_CACHE_DIR="$CAS_D6_SHARED" "$PIONC" test --release --jobs 4 "$TOPO_WS" >/dev/null
# 2. Build `app` in shared CAS (must NOT collide with lib-only `app.o`, and deps/binary must match empty CAS byte-for-byte;
#    use identical output basename `app` across subdirectories so macOS ad-hoc Mach-O codesign identifier matches!)
PION_CACHE_DIR="$CAS_D6_SHARED" "$PIONC" build --release --jobs 4 "$TOPO_WS/app" -o "$TMP_DIR/d6_shared/app" >/dev/null
PION_CACHE_DIR="$CAS_D6_EMPTY" "$PIONC" build --release --jobs 4 "$TOPO_WS/app" -o "$TMP_DIR/d6_empty/app" >/dev/null
D6_OUT_SHARED="$("$TMP_DIR/d6_shared/app")"
D6_OUT_EMPTY="$("$TMP_DIR/d6_empty/app")"
if [ -z "$D6_OUT_SHARED" ] || [ "$D6_OUT_SHARED" != "$D6_OUT_EMPTY" ]; then
  echo "FAIL [D.6-run]: shared='$D6_OUT_SHARED' empty='$D6_OUT_EMPTY'" >&2
  exit 1
fi
if ! cmp -s "$TMP_DIR/d6_shared/app" "$TMP_DIR/d6_empty/app"; then
  echo "FAIL [D.6-shared-vs-empty-bin]: native release binary differed between shared CAS (post ws test) and empty CAS" >&2
  exit 1
fi
# 3. Also build Wasm32 before and after reordering `[dependencies]` in `app/pion.toml` and `host/pion.toml`:
#    both native & Wasm32 outputs must remain 100% byte-identical AND Wasm32 deps must HIT in shared CAS!
PION_CACHE_DIR="$CAS_D6_SHARED" "$PIONC" build --release --target wasm32 --jobs 4 "$TOPO_WS/app" -o "$TMP_DIR/d6_out/app_w1.wasm" >/dev/null
wf > "$TOPO_WS/host/pion.toml" <<'EOF'
[package]
name = "host"
version = "0.1.0"
[dependencies]
zip = { path = "../zip" }
dmath = { path = "../dmath" }
text = { path = "../text" }
pixels = { path = "../pixels" }
paint = { path = "../paint" }
EOF
wf > "$TOPO_WS/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"
[dependencies]
view = { path = "../view" }
signals = { path = "../signals" }
host = { path = "../host" }
EOF
PION_CACHE_DIR="$CAS_D6_REORD" "$PIONC" build --release --jobs 4 "$TOPO_WS/app" -o "$TMP_DIR/d6_reord/app" >/dev/null
if ! cmp -s "$TMP_DIR/d6_empty/app" "$TMP_DIR/d6_reord/app"; then
  echo "FAIL [D.6-reord-native]: reordering [dependencies] changed native release binary" >&2
  exit 1
fi
PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS_D6_SHARED" "$PIONC" build --release --target wasm32 --jobs 4 "$TOPO_WS/app" -o "$TMP_DIR/d6_out/app_w2.wasm" >/dev/null 2>"$TMP_DIR/d6_out/w2.trace"
if ! cmp -s "$TMP_DIR/d6_out/app_w1.wasm" "$TMP_DIR/d6_out/app_w2.wasm"; then
  echo "FAIL [D.6-reord-wasm]: reordering [dependencies] changed wasm32 release binary" >&2
  exit 1
fi
grep -q "\[cas-wasm\] pkg=host HIT key=" "$TMP_DIR/d6_out/w2.trace" || {
  echo "FAIL [D.6-reord-wasm-hit]: expected host Wasm32 CAS HIT after reordering [dependencies]" >&2
  exit 1
}

# ==============================================================================
# Contract D.7: Dynamic LPT work-stealing pool for non-direct-object targets
# (`PION_NO_DIRECT_OBJ=1` / Windows / ARM64 Linux / iOS / Android).
# Proves that under `--jobs 2` with 5 packages, a slow unit occupying worker 0
# does NOT stall worker 1 behind a lockstep batch barrier: worker 1 must steal
# and finish >= 3 other units before releasing `slow_pkg` via FIFO (deadlocks
# deterministically on any lockstep batch-of-2 implementation; zero `sleep`).
# ==============================================================================
D7_DIR="$TMP_DIR/d7_worksteal"
D7_WS="$D7_DIR/ws"
D7_CAS="$D7_DIR/cas"
D7_DONE="$D7_DIR/done"
D7_FIFO="$D7_DIR/release.fifo"
mkdir -p "$D7_WS/slow_pkg/src" "$D7_WS/fast1/src" "$D7_WS/fast2/src" "$D7_WS/fast3/src" "$D7_WS/app/src" "$D7_CAS" "$D7_DONE"
e2e_seed_ccver "$D7_CAS"
mkfifo "$D7_FIFO"

wf > "$D7_WS/slow_pkg/pion.toml" <<'EOF'
[package]
name = "slow_pkg"
version = "0.1.0"
EOF
{
  echo 'pub fn slow_pkg_marker(x : Int) -> Int {'
  echo '  let mut s = x'
  i=0
  while [ "$i" -lt 40 ]; do
    echo "  s = s + ($i * 3 + 1)"
    i=$((i + 1))
  done
  echo '  s'
  echo '}'
} > "$D7_WS/slow_pkg/src/lib.pion"

for fn in fast1 fast2 fast3; do
  wf > "$D7_WS/$fn/pion.toml" <<EOF
[package]
name = "$fn"
version = "0.1.0"
EOF
  wf > "$D7_WS/$fn/src/lib.pion" <<EOF
pub fn get_val(x : Int) -> Int { x + 1 }
EOF
done

wf > "$D7_WS/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"
[dependencies]
slow_pkg = { path = "../slow_pkg" }
fast1 = { path = "../fast1" }
fast2 = { path = "../fast2" }
fast3 = { path = "../fast3" }
EOF
wf > "$D7_WS/app/src/main.pion" <<'EOF'
import "slow_pkg"
import "fast1"
import "fast2"
import "fast3"
pub fn main(w : World) -> Int {
  let v = slow_pkg::slow_pkg_marker(1) + fast1::get_val(1) + fast2::get_val(2) + fast3::get_val(3)
  io_println(w, "d7=" + v.to_string())
  0
}
EOF

REAL_QBE="${PION_QBE:-${PION_QBE_BIN:-$ROOT_DIR/out/qbe}}"
if [ ! -x "$REAL_QBE" ]; then
  REAL_QBE="$(dirname "$PIONC")/qbe"
fi
D7_QBE_WRAP="$D7_DIR/qbe_wrap.sh"
wf > "$D7_QBE_WRAP" <<EOF
#!/bin/sh
set -eu
SSA=""
for arg in "\$@"; do
  SSA="\$arg"
done
if [ -f "\$SSA" ] && grep -q '^export function .*slow_pkg_marker(' "\$SSA" 2>/dev/null; then
  # Block worker 0 until worker 1 has stolen and finished >= 3 fast units.
  : > "$D7_DIR/slow_seen"
  read _tok < "$D7_FIFO" || true
  ls -1 "$D7_DONE"/*.done 2>/dev/null | wc -l | tr -d ' ' > "$D7_DIR/done_before_slow"
  exec "$REAL_QBE" "\$@"
fi
"$REAL_QBE" "\$@"
rc=\$?
if [ "\$rc" -eq 0 ]; then
  : > "$D7_DONE/u_\$\$.done"
  cnt=\$(ls -1 "$D7_DONE"/*.done 2>/dev/null | wc -l | tr -d ' ')
  if [ "\$cnt" -ge 3 ] && mkdir "$D7_DIR/released" 2>/dev/null; then
    printf 'go\n' > "$D7_FIFO" &
  fi
fi
exit "\$rc"
EOF
chmod +x "$D7_QBE_WRAP"

# Bound the build with a kernel-wait deadline (zero sleep) so a lockstep-batch regression fails fast.
D7_RC=0
PION_NO_DIRECT_OBJ=1 PION_QBE="$D7_QBE_WRAP" PION_CACHE_DIR="$D7_CAS" \
  python3 -S -c '
import os, signal, subprocess, sys
p = subprocess.Popen(sys.argv[1:], start_new_session=True)
try:
    sys.exit(p.wait(timeout=20))
except subprocess.TimeoutExpired:
    try:
        os.killpg(os.getpgid(p.pid), signal.SIGKILL)
    except OSError:
        p.kill()
    p.wait()
    sys.exit(124)
' "$PIONC" build --jobs 2 -o "$D7_DIR/app_bin" "$D7_WS/app" >"$D7_DIR/build.log" 2>&1 || D7_RC=$?
if [ "$D7_RC" -ne 0 ]; then
  echo "FAIL [D.7-worksteal]: non-direct-obj --jobs 2 failed/stalled (rc=$D7_RC; lockstep batch barrier?)" >&2
  cat "$D7_DIR/build.log" >&2
  exit 1
fi
if [ ! -f "$D7_DIR/slow_seen" ]; then
  echo "FAIL [D.7-worksteal]: wrapper never intercepted slow_pkg_marker (test would be vacuous)" >&2
  exit 1
fi
if [ ! -d "$D7_DIR/released" ]; then
  echo "FAIL [D.7-worksteal]: expected worker 1 to finish >=3 units and release FIFO" >&2
  exit 1
fi
D7_DONE_BEFORE="$(cat "$D7_DIR/done_before_slow" 2>/dev/null || echo 0)"
if [ "$D7_DONE_BEFORE" -lt 3 ]; then
  echo "FAIL [D.7-worksteal]: expected >=3 fast units done before slow_pkg resumed, got $D7_DONE_BEFORE" >&2
  exit 1
fi
D7_OUT="$("$D7_DIR/app_bin")"
if [ "$D7_OUT" != "d7=2390" ]; then
  echo "FAIL [D.7-worksteal]: unexpected output '$D7_OUT' (expected d7=2390)" >&2
  exit 1
fi

# Also exercise drv_build_multi_pkg_native's multi-file non-direct-obj pool path.
D7_MULTI="$D7_DIR/multi"
mkdir -p "$D7_MULTI" "$D7_DIR/cas_multi"
e2e_seed_ccver "$D7_DIR/cas_multi"
wf > "$D7_MULTI/a.pion" <<'EOF'
pub fn fa() -> Int { 10 }
EOF
wf > "$D7_MULTI/b.pion" <<'EOF'
pub fn fb() -> Int { 20 }
EOF
wf > "$D7_MULTI/c.pion" <<'EOF'
pub fn main(w : World) -> Int {
  io_println(w, "d7m=" + (fa() + fb()).to_string())
  0
}
EOF
PION_NO_DIRECT_OBJ=1 PION_CACHE_DIR="$D7_DIR/cas_multi" \
  "$PIONC" build --jobs 2 -o "$D7_DIR/multi_bin" "$D7_MULTI/a.pion" "$D7_MULTI/b.pion" "$D7_MULTI/c.pion"
D7M_OUT="$("$D7_DIR/multi_bin")"
if [ "$D7M_OUT" != "d7m=30" ]; then
  echo "FAIL [D.7-multi]: unexpected output '$D7M_OUT' (expected d7m=30)" >&2
  exit 1
fi

# -----------------------------------------------------------------------------
# Contract D.8 (#474): multi-process concurrent cold CAS Wasm32 plugin parity
# + checkout-directory-name independence (solo vs serial vs concurrent vs dir).
# -----------------------------------------------------------------------------
D8_DIR="$TMP_DIR/d8_p474"
mkdir -p "$D8_DIR/monoid/sub/proto/src" "$D8_DIR/monoid/sub/sdk/src"
wf > "$D8_DIR/monoid/sub/proto/pion.toml" <<'EOF'
[package]
name = "d8_proto"
EOF
wf > "$D8_DIR/monoid/sub/proto/src/lib.pion" <<'EOF'
pub enum InvRes {
  Ok(Int)
  Fail(String)
}
EOF
wf > "$D8_DIR/monoid/sub/sdk/pion.toml" <<'EOF'
[package]
name = "d8_sdk"

[dependencies]
d8_proto = { path = "../proto" }
EOF
wf > "$D8_DIR/monoid/sub/sdk/src/lib.pion" <<'EOF'
import "d8_proto" as pr
pub fn done(v : Int) -> pr::InvRes { pr::InvRes::Ok(v + 7) }
pub fn fail(msg : String) -> pr::InvRes { pr::InvRes::Fail(msg) }
pub fn helper1(x : Int) -> Int { x * 2 + 1 }
pub fn helper2(x : Int) -> Int { x * 3 + 2 }
EOF
for _a in app_a app_b app_c; do
  mkdir -p "$D8_DIR/monoid/sub/$_a/src"
  wf > "$D8_DIR/monoid/sub/$_a/pion.toml" <<EOF
[package]
name = "d8_${_a}"

[dependencies]
d8_proto = { path = "../proto" }
d8_sdk = { path = "../sdk" }
EOF
  wf > "$D8_DIR/monoid/sub/$_a/src/lib.pion" <<EOF
import "d8_proto" as pr
import "d8_sdk" as sdk

pub extern "C" fn run_plugin(x : Int) -> Int {
  let r = if x > 0 { sdk::done(x) } else { sdk::fail("${_a}") }
  let h = sdk::helper1(x) + sdk::helper2(x)
  match r {
    pr::InvRes::Ok(v) if v > 0 => v + h
    pr::InvRes::Fail(s) => s.length() + h
    pr::InvRes::Ok(v) => v - h
  }
}
EOF
done
cp -R "$D8_DIR/monoid" "$D8_DIR/m10982"

d8_build() {
  _log="${3}.log"
  if ! (cd "$1" && PION_NO_WASM_OPT=1 PION_CACHE_DIR="$2" "$PIONC" build --release --target wasm32 --wasm-plugin --wasm-trap-panic --no-main -o "$3" "sub/$4") >"$_log" 2>&1; then
    echo "FAIL [D.8-#474]: build failed for $4 in $1:" >&2
    cat "$_log" >&2
    return 1
  fi
  rm -f "$_log"
}

mkdir -p "$D8_DIR/out_solo" "$D8_DIR/out_ser" "$D8_DIR/out_m10982"
for _a in app_a app_b app_c; do
  d8_build "$D8_DIR/monoid" "$D8_DIR/cas_solo_$_a" "$D8_DIR/out_solo/$_a.wasm" "$_a"
done
for _a in app_a app_b app_c; do
  d8_build "$D8_DIR/monoid" "$D8_DIR/cas_ser" "$D8_DIR/out_ser/$_a.wasm" "$_a"
done
for _a in app_c app_b app_a; do
  d8_build "$D8_DIR/m10982" "$D8_DIR/cas_m10982" "$D8_DIR/out_m10982/$_a.wasm" "$_a"
done
for _r in 1 2 3; do
  mkdir -p "$D8_DIR/out_par_$_r"
  _pids=""
  for _a in app_a app_b app_c; do
    d8_build "$D8_DIR/monoid" "$D8_DIR/cas_par_$_r" "$D8_DIR/out_par_$_r/$_a.wasm" "$_a" &
    _pids="$_pids $!"
  done
  for _p in $_pids; do wait "$_p"; done
done
for _a in app_a app_b app_c; do
  for _d in out_ser out_m10982 out_par_1 out_par_2 out_par_3; do
    if ! cmp -s "$D8_DIR/out_solo/$_a.wasm" "$D8_DIR/$_d/$_a.wasm"; then
      echo "FAIL [D.8-#474]: $_a.wasm differs between out_solo and $_d" >&2
      exit 1
    fi
  done
  if grep -a -q "m10982" "$D8_DIR/out_m10982/$_a.wasm" || grep -a -q "monoid" "$D8_DIR/out_solo/$_a.wasm"; then
    echo "FAIL [D.8-#474]: checkout directory name leaked into $_a.wasm" >&2
    exit 1
  fi
done

}

# C.6-C.9 build their own workspaces and CASes (nothing from workspace_cases).
c_sources_and_ssa_cases() {
# C.6: Parallel workspace c_sources compilation (--jobs 1 vs --jobs 4 across 3 packages)
WS_CS="$TMP_DIR/ws_cstub_par"
mkdir -p "$WS_CS/c1/src" "$WS_CS/c2/src" "$WS_CS/app/src"
wf > "$WS_CS/c1/pion.toml" <<'EOF'
[package]
name = "c1"
version = "0.1.0"
[link]
c_sources = ["c1.c"]
EOF
wf > "$WS_CS/c1/c1.c" <<'EOF'
#include <stdint.h>
int64_t c1_val(int64_t x) { return x * 3 + 1; }
EOF
wf > "$WS_CS/c1/src/lib.pion" <<'EOF'
extern "C" fn c1_val(x : Int) -> Int
pub fn get1(x : Int) -> Int { unsafe { c1_val(x) } }
EOF
wf > "$WS_CS/c2/pion.toml" <<'EOF'
[package]
name = "c2"
version = "0.1.0"
[link]
c_sources = ["c2.c"]
EOF
wf > "$WS_CS/c2/c2.c" <<'EOF'
#include <stdint.h>
int64_t c2_val(int64_t x) { return x * 5 + 2; }
EOF
wf > "$WS_CS/c2/src/lib.pion" <<'EOF'
extern "C" fn c2_val(x : Int) -> Int
pub fn get2(x : Int) -> Int { unsafe { c2_val(x) } }
EOF
wf > "$WS_CS/app/pion.toml" <<'EOF'
[package]
name = "app_cs"
version = "0.1.0"
[dependencies]
c1 = { path = "../c1" }
c2 = { path = "../c2" }
EOF
wf > "$WS_CS/app/src/main.pion" <<'EOF'
import "c1"
import "c2"
pub fn main(w : World) -> Int {
  io_println(w, "cs=" + (c1::get1(4) + c2::get2(6)).to_string())
  0
}
EOF
CAS_C6_1="$TMP_DIR/cas_c6_j1"
CAS_C6_4="$TMP_DIR/cas_c6_j4"
mkdir -p "$CAS_C6_1" "$CAS_C6_4"
e2e_seed_ccver "$CAS_C6_1"
e2e_seed_ccver "$CAS_C6_4"
PION_CACHE_DIR="$CAS_C6_1" "$PIONC" build --jobs 1 -o "$TMP_DIR/c6_j1" "$WS_CS/app"
PION_CACHE_DIR="$CAS_C6_4" "$PIONC" build --jobs 4 -o "$TMP_DIR/c6_j4" "$WS_CS/app"
assert_ssa_empty "C.6-cstub-j1" "$CAS_C6_1"
assert_ssa_empty "C.6-cstub-j4" "$CAS_C6_4"
test "$("$TMP_DIR/c6_j1")" = "cs=45"
test "$("$TMP_DIR/c6_j4")" = "cs=45"

# C.7: Downstream package type error leaves cas/ssa/ empty (and no leaked temp SSA)
WS_ERR="$TMP_DIR/ws_err_ssa"
mkdir -p "$WS_ERR/ok_dep/src" "$WS_ERR/bad_app/src"
wf > "$WS_ERR/ok_dep/pion.toml" <<'EOF'
[package]
name = "ok_dep"
version = "0.1.0"
EOF
wf > "$WS_ERR/ok_dep/src/lib.pion" <<'EOF'
pub fn ok_val(x : Int) -> Int { x + 1 }
EOF
wf > "$WS_ERR/bad_app/pion.toml" <<'EOF'
[package]
name = "bad_app"
version = "0.1.0"
[dependencies]
ok_dep = { path = "../ok_dep" }
EOF
wf > "$WS_ERR/bad_app/src/main.pion" <<'EOF'
import "ok_dep"
pub fn main(w : World) -> Int {
  let _ : String = ok_dep::ok_val(1)
  0
}
EOF
CAS_C7="$TMP_DIR/cas_c7_err"
mkdir -p "$CAS_C7"
e2e_seed_ccver "$CAS_C7"
if PION_CACHE_DIR="$CAS_C7" "$PIONC" build --jobs 4 -o "$TMP_DIR/c7_bad" "$WS_ERR/bad_app" >/dev/null 2>&1; then
  echo "FAIL [C.7]: expected downstream type error to fail build" >&2
  exit 1
fi
assert_ssa_empty "C.7-type-err" "$CAS_C7"

# C.8: `pionc test` leaves cas/ssa/ empty
WS_T="$TMP_DIR/ws_test_ssa"
mkdir -p "$WS_T/tdep/src" "$WS_T/tapp/src"
wf > "$WS_T/tdep/pion.toml" <<'EOF'
[package]
name = "tdep"
version = "0.1.0"
EOF
wf > "$WS_T/tdep/src/lib.pion" <<'EOF'
pub fn dbl(x : Int) -> Int { x * 2 }
EOF
wf > "$WS_T/tapp/pion.toml" <<'EOF'
[package]
name = "tapp"
version = "0.1.0"
[dependencies]
tdep = { path = "../tdep" }
EOF
wf > "$WS_T/tapp/src/lib.pion" <<'EOF'
import "tdep"
pub fn quad(x : Int) -> Int { tdep::dbl(tdep::dbl(x)) }
test "quad_ok" {
  if quad(3) != 12 {
    panic()
  }
}
EOF
CAS_C8="$TMP_DIR/cas_c8_test"
mkdir -p "$CAS_C8"
e2e_seed_ccver "$CAS_C8"
T_JSON="$(PION_CACHE_DIR="$CAS_C8" "$PIONC" test --json --jobs 4 "$WS_T/tapp")"
printf '%s' "$T_JSON" | grep -q '"ok":true'
printf '%s' "$T_JSON" | grep -q '"failed":0'
assert_ssa_empty "C.8-pionc-test" "$CAS_C8"

# C.9: Large workspace (>64 KB ancestor + >64 KB siblings) --jobs 1 vs --jobs 4 byte-for-byte parity
# plus orphan ssa_tmp/.pion_ws.* crash-reaping check
WS_BIG="$TMP_DIR/ws_big_anc"
mkdir -p "$WS_BIG/anc/src" "$WS_BIG/s1/src" "$WS_BIG/s2/src" "$WS_BIG/app/src"
python3 -S - "$WS_BIG" <<'PYBIG'
import os, sys
root = sys.argv[1]
open(os.path.join(root, "anc/pion.toml"), "w").write('[package]\nname = "anc"\nversion = "0.1.0"\n')
with open(os.path.join(root, "anc/src/lib.pion"), "w") as f:
    for i in range(1800):
        f.write(f"pub fn anc_f{i}(x : Int) -> Int {{ x + {i} }}\n")
    f.write("pub fn anc_sum(x : Int) -> Int { anc_f0(x) + anc_f1799(x) }\n")
for sname, mult in [("s1", 3), ("s2", 5)]:
    open(os.path.join(root, f"{sname}/pion.toml"), "w").write(
        f'[package]\nname = "{sname}"\nversion = "0.1.0"\n[dependencies]\nanc = {{ path = "../anc" }}\n'
    )
    with open(os.path.join(root, f"{sname}/src/lib.pion"), "w") as f:
        f.write('import "anc"\n')
        for i in range(1200):
            f.write(f"fn {sname}_p{i}(x : Int) -> Int {{ x + {i} }}\n")
        f.write(f"pub fn {sname}_run(x : Int) -> Int {{ anc::anc_sum(x) * {mult} + {sname}_p1199(1) }}\n")
open(os.path.join(root, "app/pion.toml"), "w").write(
    '[package]\nname = "big_app"\nversion = "0.1.0"\n[dependencies]\ns1 = { path = "../s1" }\ns2 = { path = "../s2" }\n'
)
open(os.path.join(root, "app/src/main.pion"), "w").write(
    'import "s1"\nimport "s2"\npub fn main(w : World) -> Int {\n  io_println(w, "big=" + (s1::s1_run(10) + s2::s2_run(10)).to_string())\n  0\n}\n'
)
PYBIG
CAS_C9_1="$TMP_DIR/cas_c9_j1"
CAS_C9_4="$TMP_DIR/cas_c9_j4"
mkdir -p "$CAS_C9_1" "$CAS_C9_4/ssa_tmp/.pion_ws.999999.1"
e2e_seed_ccver "$CAS_C9_1"
e2e_seed_ccver "$CAS_C9_4"
: > "$CAS_C9_4/ssa_tmp/.pion_ws.999999.1/.lock"
printf 'stale orphan ssa\n' > "$CAS_C9_4/ssa_tmp/.pion_ws.999999.1/orphan.ssa"
PION_CACHE_DIR="$CAS_C9_1" "$PIONC" build --jobs 1 -o "$TMP_DIR/c9_j1" "$WS_BIG/app"
PION_CACHE_DIR="$CAS_C9_4" "$PIONC" build --jobs 4 -o "$TMP_DIR/c9_j4" "$WS_BIG/app"
assert_ssa_empty "C.9-big-j1" "$CAS_C9_1"
assert_ssa_empty "C.9-big-j4" "$CAS_C9_4"
assert_cas_parity "C.9-big-anc-parity" "$CAS_C9_1" "$CAS_C9_4"
test ! -d "$CAS_C9_4/ssa_tmp/.pion_ws.999999.1"
test "$("$TMP_DIR/c9_j1")" = "$("$TMP_DIR/c9_j4")"

echo "Contract C.6-C.9 (parallel c_sources, downstream type error, pionc test and big-ancestor parity with an empty cas/ssa/): OK"
}

# ==============================================================================
# Contract E: Persistent CoW fork() DAG worker pool (default thresholds, < 16 KB pkgs)
# ==============================================================================
fork_pool_cases() {
WS_FP="$TMP_DIR/ws_fork_pool"
mkdir -p "$WS_FP"
python3 -S - "$WS_FP" <<'PY'
import os, sys
root = sys.argv[1]

def write_pkg(name, deps, body_fn):
    d = os.path.join(root, name)
    os.makedirs(os.path.join(d, "src"), exist_ok=True)
    with open(os.path.join(d, "pion.toml"), "w") as f:
        f.write(f'[package]\nname = "{name}"\nversion = "0.1.0"\n\n[dependencies]\n')
        for dep in deps:
            f.write(f'{dep} = {{ path = "../{dep}" }}\n')
    with open(os.path.join(d, "src", "lib.pion"), "w") as f:
        f.write(body_fn())

write_pkg("fp_core", [], lambda: (
    "pub struct Acc { pub x : Int, pub y : Int }\n"
    "pub fn mk(a : Int, b : Int) -> Acc { Acc::{ x: a, y: b } }\n"
    "pub fn mix(v : Acc, k : Int) -> Int { (v.x * 31 + v.y * 17 + k) & 0x3fffffff }\n"
))

mids = [f"fp_m{i}" for i in range(8)]
for i, m in enumerate(mids):
    def make_body(idx=i):
        lines = ['import "fp_core" as c']
        for k in range(6):
            lines.append(f'fn helper_{k}(n : Int) -> Int {{')
            lines.append(f'  let a = c::mk(n + {idx + k + 1}, n * 2 + {idx + k + 3})')
            lines.append(f'  c::mix(a, {idx * 7 + k * 11 + 5})')
            lines.append('}')
        lines.append('pub fn compute(n : Int) -> Int {')
        lines.append('  ' + ' + '.join(f'helper_{k}(n + {k})' for k in range(6)))
        lines.append('}')
        return "\n".join(lines) + "\n"
    write_pkg(m, ["fp_core"], make_body)

adir = os.path.join(root, "fp_app")
os.makedirs(os.path.join(adir, "src"), exist_ok=True)
with open(os.path.join(adir, "pion.toml"), "w") as f:
    f.write('[package]\nname = "fp_app"\nversion = "0.1.0"\n\n[dependencies]\n')
    for m in mids:
        f.write(f'{m} = {{ path = "../{m}" }}\n')
with open(os.path.join(adir, "src", "main.pion"), "w") as f:
    for m in mids:
        f.write(f'import "{m}" as {m}\n')
    f.write('pub fn main(world : World) -> Int {\n')
    expr = " + ".join(f"{m}::compute({i + 10})" for i, m in enumerate(mids))
    f.write(f'  let total = {expr}\n')
    f.write('  io_println(world, total.to_string())\n  0\n}\n')
PY

CAS_FP_J1="$TMP_DIR/cas_fp_j1"
CAS_FP_J4="$TMP_DIR/cas_fp_j4"
METRICS_FP_J4="$TMP_DIR/fp_j4.jsonl"
mkdir -p "$CAS_FP_J1" "$CAS_FP_J4" "$TMP_DIR/fp_j1" "$TMP_DIR/fp_j4"
e2e_seed_ccver "$CAS_FP_J1"
e2e_seed_ccver "$CAS_FP_J4"

env -u PION_WS_PAR_MIN_PKG_BYTES -u PION_WS_PAR_MAX_ANC_BYTES \
    -u PION_TEST_WS_PRE_PUBLISH_BARRIER -u PION_NO_FORK_EMIT \
    PION_CACHE_DIR="$CAS_FP_J1" \
    "$PIONC" build --release --jobs 1 -o "$TMP_DIR/fp_j1/app" "$WS_FP/fp_app"
FP_OUT_J1="$("$TMP_DIR/fp_j1/app")"

env -u PION_WS_PAR_MIN_PKG_BYTES -u PION_WS_PAR_MAX_ANC_BYTES \
    -u PION_TEST_WS_PRE_PUBLISH_BARRIER -u PION_NO_FORK_EMIT \
    PION_CACHE_DIR="$CAS_FP_J4" PION_SCALE_METRICS_OUT="$METRICS_FP_J4" \
    "$PIONC" build --release --jobs 4 -o "$TMP_DIR/fp_j4/app" "$WS_FP/fp_app"
FP_OUT_J4="$("$TMP_DIR/fp_j4/app")"

if [ "$FP_OUT_J1" != "$FP_OUT_J4" ]; then
  echo "FAIL [E.1]: runtime output mismatch j1=$FP_OUT_J1 vs j4=$FP_OUT_J4" >&2
  exit 1
fi
if ! cmp -s "$TMP_DIR/fp_j1/app" "$TMP_DIR/fp_j4/app"; then
  echo "FAIL [E.1]: --jobs 1 vs --jobs 4 binary not byte-identical for small-pkg fork pool" >&2
  exit 1
fi
assert_cas_parity "E.1-fork-pool-small-pkgs" "$CAS_FP_J1" "$CAS_FP_J4"

python3 -S - "$METRICS_FP_J4" "$CAS_FP_J4" <<'PY'
import json, os, platform, sys
metrics_path, cas_dir = sys.argv[1:3]
cpus = os.cpu_count() or 1
is_posix = platform.system() in ("Linux", "Darwin")
with open(metrics_path, "r", encoding="utf-8") as f:
    rows = [json.loads(line) for line in f if line.strip()]
ws_rows = [r for r in rows if r.get("phase") == "ws_dag"]
if not ws_rows:
    raise SystemExit("FAIL [E.1]: missing ws_dag metrics row")
m = ws_rows[0]
if is_posix and cpus >= 2:
    if m.get("serial_fallback_reason") != "none":
        raise SystemExit(f"FAIL [E.1]: unexpected fallback {m.get('serial_fallback_reason')!r}")
    if m.get("dag_worker_dispatched", 0) < 8:
        raise SystemExit(f"FAIL [E.1]: expected dag_worker_dispatched >= 8, got {m.get('dag_worker_dispatched')}")
    if m.get("dag_parent_small", 0) != 0:
        raise SystemExit(f"FAIL [E.1]: expected dag_parent_small == 0, got {m.get('dag_parent_small')}")
stage_root = os.path.join(cas_dir, "ws_stage")
if os.path.isdir(stage_root):
    leftovers = [x for x in os.listdir(stage_root) if x.startswith("s_")]
    if leftovers:
        raise SystemExit(f"FAIL [E.1]: leftover ws_stage directories: {leftovers}")
PY

# E.2: Deterministic minimum-topo-index error arbitration under persistent fork pool
WS_FP_ERR="$TMP_DIR/ws_fork_pool_err"
cp -R "$WS_FP" "$WS_FP_ERR"
printf 'pub fn broken_m1() -> Int { "not_an_int" }\n' >> "$WS_FP_ERR/fp_m1/src/lib.pion"
printf 'pub fn broken_m5() -> Int { "also_not_an_int" }\n' >> "$WS_FP_ERR/fp_m5/src/lib.pion"

CAS_FP_E1="$TMP_DIR/cas_fp_err1"
CAS_FP_E4="$TMP_DIR/cas_fp_err4"
mkdir -p "$CAS_FP_E1" "$CAS_FP_E4"
e2e_seed_ccver "$CAS_FP_E1"
e2e_seed_ccver "$CAS_FP_E4"
set +e
env -u PION_WS_PAR_MIN_PKG_BYTES -u PION_WS_PAR_MAX_ANC_BYTES \
    -u PION_TEST_WS_PRE_PUBLISH_BARRIER -u PION_NO_FORK_EMIT \
    PION_CACHE_DIR="$CAS_FP_E1" \
    "$PIONC" build --release --jobs 1 --json -o "$TMP_DIR/fp_err_out" "$WS_FP_ERR/fp_app" \
    >"$TMP_DIR/fp_err_j1.out" 2>"$TMP_DIR/fp_err_j1.err"
RC_E1=$?
env -u PION_WS_PAR_MIN_PKG_BYTES -u PION_WS_PAR_MAX_ANC_BYTES \
    -u PION_TEST_WS_PRE_PUBLISH_BARRIER -u PION_NO_FORK_EMIT \
    PION_CACHE_DIR="$CAS_FP_E4" \
    "$PIONC" build --release --jobs 4 --json -o "$TMP_DIR/fp_err_out" "$WS_FP_ERR/fp_app" \
    >"$TMP_DIR/fp_err_j4.out" 2>"$TMP_DIR/fp_err_j4.err"
RC_E4=$?
set -e
if [ "$RC_E1" -eq 0 ] || [ "$RC_E1" -ne "$RC_E4" ]; then
  echo "FAIL [E.2]: error exit code mismatch j1=$RC_E1 vs j4=$RC_E4" >&2
  exit 1
fi
if ! cmp -s "$TMP_DIR/fp_err_j1.out" "$TMP_DIR/fp_err_j4.out" || ! cmp -s "$TMP_DIR/fp_err_j1.err" "$TMP_DIR/fp_err_j4.err"; then
  echo "FAIL [E.2]: --jobs 1 vs --jobs 4 error diagnostics differ under fork pool" >&2
  diff -u "$TMP_DIR/fp_err_j1.out" "$TMP_DIR/fp_err_j4.out" >&2 || true
  diff -u "$TMP_DIR/fp_err_j1.err" "$TMP_DIR/fp_err_j4.err" >&2 || true
  exit 1
fi
echo "Contract E.1-E.2 (persistent CoW fork pool small-pkg dispatch + byte-identical binary/CAS parity + min-topo error arbitration + stage cleanup): OK"

# E.3: Wasm32 workspace parallel build under default thresholds (fork pool + byte-identical .wasm)
CAS_FP_W1="$TMP_DIR/cas_fp_wasm1"
CAS_FP_W4="$TMP_DIR/cas_fp_wasm4"
METRICS_FP_W4="$TMP_DIR/fp_wasm4.jsonl"
mkdir -p "$CAS_FP_W1" "$CAS_FP_W4"
e2e_seed_ccver "$CAS_FP_W1"
e2e_seed_ccver "$CAS_FP_W4"
env -u PION_WS_PAR_MIN_PKG_BYTES -u PION_WS_PAR_MAX_ANC_BYTES \
    -u PION_TEST_WS_PRE_PUBLISH_BARRIER -u PION_NO_FORK_EMIT \
    PION_NO_WASM_OPT=1 PION_CACHE_DIR="$CAS_FP_W1" \
    "$PIONC" build --release --target wasm32 --jobs 1 -o "$TMP_DIR/fp_j1.wasm" "$WS_FP/fp_app"
env -u PION_WS_PAR_MIN_PKG_BYTES -u PION_WS_PAR_MAX_ANC_BYTES \
    -u PION_TEST_WS_PRE_PUBLISH_BARRIER -u PION_NO_FORK_EMIT \
    PION_NO_WASM_OPT=1 PION_CACHE_DIR="$CAS_FP_W4" PION_SCALE_METRICS_OUT="$METRICS_FP_W4" \
    "$PIONC" build --release --target wasm32 --jobs 4 -o "$TMP_DIR/fp_j4.wasm" "$WS_FP/fp_app"
if ! cmp -s "$TMP_DIR/fp_j1.wasm" "$TMP_DIR/fp_j4.wasm"; then
  echo "FAIL [E.3]: Wasm32 --jobs 1 vs --jobs 4 .wasm not byte-identical under fork pool" >&2
  exit 1
fi
python3 -S - "$METRICS_FP_W4" <<'PY'
import json, os, platform, sys
cpus = os.cpu_count() or 1
is_posix = platform.system() in ("Linux", "Darwin")
with open(sys.argv[1], "r", encoding="utf-8") as f:
    rows = [json.loads(line) for line in f if line.strip()]
ws_rows = [r for r in rows if r.get("phase") == "ws_dag"]
if not ws_rows:
    raise SystemExit("FAIL [E.3]: missing Wasm32 ws_dag metrics row")
m = ws_rows[0]
if is_posix and cpus >= 2:
    if m.get("dag_worker_dispatched", 0) < 8:
        raise SystemExit(f"FAIL [E.3]: Wasm32 expected dag_worker_dispatched >= 8, got {m.get('dag_worker_dispatched')}")
    if m.get("dag_parent_small", 0) != 0:
        raise SystemExit(f"FAIL [E.3]: Wasm32 expected dag_parent_small == 0, got {m.get('dag_parent_small')}")
PY

# E.4: 3-package isolation + E_PRIVATE_SYMBOL --json determinism (--jobs 1 == --jobs 4)
WS_PRIV="$TMP_DIR/ws_fp_priv_sym"
mkdir -p "$WS_PRIV"
python3 -S - "$WS_PRIV" <<'PY'
import os, sys
root = sys.argv[1]
def wp(name, deps, src):
    d = os.path.join(root, name)
    os.makedirs(os.path.join(d, "src"), exist_ok=True)
    with open(os.path.join(d, "pion.toml"), "w") as f:
        f.write(f'[package]\nname = "{name}"\nversion = "0.1.0"\n\n[dependencies]\n')
        for dep in deps:
            f.write(f'{dep} = {{ path = "../{dep}" }}\n')
    with open(os.path.join(d, "src", "lib.pion"), "w") as f:
        f.write(src)

pad = "\n".join(f"pub fn pad_{i}(x : Int) -> Int {{ x + {i} }}" for i in range(40)) + "\n"
wp("ep_core_a", [], "fn secret_helper(x : Int) -> Int { x + 99 }\npub fn pub_ok(x : Int) -> Int { secret_helper(x) }\n" + pad)
wp("ep_core_b", [], "pub fn pub_b(x : Int) -> Int { x * 3 + 7 }\n" + pad)
wp("ep_a", ["ep_core_a", "ep_core_b"], 'import "ep_core_a" as ca\nimport "ep_core_b" as cb\npub fn fa(x : Int) -> Int { ca::pub_ok(x) + cb::pub_b(x) }\n' + pad)
wp("ep_b", ["ep_core_a", "ep_core_b"], 'import "ep_core_a" as ca\nimport "ep_core_b" as cb\npub fn fb(x : Int) -> Int { ca::secret_helper(x) + cb::pub_b(x) }\n' + pad)
wp("ep_c", ["ep_core_a", "ep_core_b"], 'import "ep_core_a" as ca\nimport "ep_core_b" as cb\npub fn fc(x : Int) -> Int { ca::pub_ok(x + 2) + cb::pub_b(x) }\n' + pad)
adir = os.path.join(root, "ep_app")
os.makedirs(os.path.join(adir, "src"), exist_ok=True)
with open(os.path.join(adir, "pion.toml"), "w") as f:
    f.write('[package]\nname = "ep_app"\nversion = "0.1.0"\n\n[dependencies]\nep_a = { path = "../ep_a" }\nep_b = { path = "../ep_b" }\nep_c = { path = "../ep_c" }\n')
with open(os.path.join(adir, "src", "main.pion"), "w") as f:
    f.write('import "ep_a" as a\nimport "ep_b" as b\nimport "ep_c" as c\npub fn main() -> Int { a::fa(1) + b::fb(2) + c::fc(3) }\n')
PY
CAS_PRIV1="$TMP_DIR/cas_fp_priv1"
CAS_PRIV4="$TMP_DIR/cas_fp_priv4"
mkdir -p "$CAS_PRIV1" "$CAS_PRIV4"
e2e_seed_ccver "$CAS_PRIV1"
e2e_seed_ccver "$CAS_PRIV4"
set +e
env -u PION_WS_PAR_MIN_PKG_BYTES -u PION_WS_PAR_MAX_ANC_BYTES \
    -u PION_TEST_WS_PRE_PUBLISH_BARRIER -u PION_NO_FORK_EMIT \
    PION_CACHE_DIR="$CAS_PRIV1" \
    "$PIONC" build --release --jobs 1 --json -o "$TMP_DIR/fp_priv_out" "$WS_PRIV/ep_app" \
    >"$TMP_DIR/fp_priv_j1.out" 2>"$TMP_DIR/fp_priv_j1.err"
RC_P1=$?
env -u PION_WS_PAR_MIN_PKG_BYTES -u PION_WS_PAR_MAX_ANC_BYTES \
    -u PION_TEST_WS_PRE_PUBLISH_BARRIER -u PION_NO_FORK_EMIT \
    PION_CACHE_DIR="$CAS_PRIV4" \
    "$PIONC" build --release --jobs 4 --json -o "$TMP_DIR/fp_priv_out" "$WS_PRIV/ep_app" \
    >"$TMP_DIR/fp_priv_j4.out" 2>"$TMP_DIR/fp_priv_j4.err"
RC_P4=$?
set -e
if [ "$RC_P1" -eq 0 ] || [ "$RC_P1" -ne "$RC_P4" ]; then
  echo "FAIL [E.4]: E_PRIVATE_SYMBOL exit code mismatch j1=$RC_P1 vs j4=$RC_P4" >&2
  exit 1
fi
if ! grep -q "E_PRIVATE_SYMBOL" "$TMP_DIR/fp_priv_j1.out"; then
  echo "FAIL [E.4]: expected E_PRIVATE_SYMBOL diagnostic" >&2
  cat "$TMP_DIR/fp_priv_j1.out" >&2
  exit 1
fi
if ! cmp -s "$TMP_DIR/fp_priv_j1.out" "$TMP_DIR/fp_priv_j4.out" || ! cmp -s "$TMP_DIR/fp_priv_j1.err" "$TMP_DIR/fp_priv_j4.err"; then
  echo "FAIL [E.4]: E_PRIVATE_SYMBOL --json differs between --jobs 1 and --jobs 4" >&2
  diff -u "$TMP_DIR/fp_priv_j1.out" "$TMP_DIR/fp_priv_j4.out" >&2 || true
  exit 1
fi

# E.5: Fault injection — SIGKILL 1 fork worker (no deadlock) & SIGKILL all fork workers (no SIGPIPE)
python3 -S - "$PIONC" "$TMP_DIR" <<'PY'
import json, os, platform, re, select, signal, subprocess, sys, time
from contextlib import ExitStack

pionc, tmp_dir = sys.argv[1:3]
if platform.system() not in ("Linux", "Darwin"):
    sys.exit(0)
cpus = (len(os.sched_getaffinity(0)) if hasattr(os, "sched_getaffinity")
        else os.sysconf("SC_NPROCESSORS_ONLN") if hasattr(os, "sysconf")
        else (os.cpu_count() or 1))
if cpus < 2:
    sys.exit(0)
# The CLI caps jobs by online CPUs, which can exceed our affinity mask.
# Limit the pool itself so kill_all targets every worker under taskset too.
expected = min(4, cpus)

ws = os.path.join(tmp_dir, "ws_fp_fault")
os.makedirs(ws, exist_ok=True)
def write_pkg(name, deps, n_fns):
    d = os.path.join(ws, name)
    os.makedirs(os.path.join(d, "src"), exist_ok=True)
    with open(os.path.join(d, "pion.toml"), "w") as f:
        f.write(f'[package]\nname = "{name}"\nversion = "0.1.0"\n\n[dependencies]\n')
        for dep in deps:
            f.write(f'{dep} = {{ path = "../{dep}" }}\n')
    lines = [f'import "{dep}" as {dep}' for dep in deps]
    for k in range(n_fns):
        if deps:
            lines.append(f'fn f_{k}(x : Int) -> Int {{ {deps[0]}::entry(x + {k}) + {k * 3 + 1} }}')
        else:
            lines.append(f'fn f_{k}(x : Int) -> Int {{ (x * 7 + {k * 13 + 5}) & 0x3fffffff }}')
    lines.append('pub fn entry(x : Int) -> Int { ' + ' + '.join(f'f_{k}(x)' for k in range(min(n_fns, 8))) + ' }')
    with open(os.path.join(d, "src", "lib.pion"), "w") as f:
        f.write("\n".join(lines) + "\n")

write_pkg("fl_core", [], 40)
mids = [f"fl_m{i}" for i in range(16)]
for m in mids:
    write_pkg(m, ["fl_core"], 160)
# One mid has 120 files, so it is emitted as groups of files that call each other.
for i in range(119):
    more = f" + stripe_{i + 47}(x)" if i < 72 else ""
    with open(os.path.join(ws, mids[0], "src", f"stripe_{i}.pion"), "w") as f:
        f.write(f"pub fn stripe_{i}(x : Int) -> Int {{ x + {i}{more} }}\n")
adir = os.path.join(ws, "fl_app")
os.makedirs(os.path.join(adir, "src"), exist_ok=True)
with open(os.path.join(adir, "pion.toml"), "w") as f:
    f.write('[package]\nname = "fl_app"\nversion = "0.1.0"\n\n[dependencies]\n')
    for m in mids:
        f.write(f'{m} = {{ path = "../{m}" }}\n')
with open(os.path.join(adir, "src", "main.pion"), "w") as f:
    for m in mids:
        f.write(f'import "{m}" as {m}\n')
    f.write('pub fn main(w : World) -> Int {\n  let s = ' + ' + '.join(f'{m}::entry(3)' for m in mids) + '\n  io_println(w, (s & 0x3fffffff).to_string())\n  0\n}\n')

base_env = dict(os.environ)
for k in ("PION_WS_PAR_MIN_PKG_BYTES", "PION_WS_PAR_MAX_ANC_BYTES", "PION_TEST_WS_PRE_PUBLISH_BARRIER", "PION_TEST_FORK_POOL_BARRIER", "PION_NO_FORK_EMIT", "PION_STRICT_PARALLEL"):
    base_env.pop(k, None)

cas_ref = os.path.join(tmp_dir, "cas_fl_ref")
ref_dir = os.path.join(tmp_dir, "fl_ref")
os.makedirs(cas_ref, exist_ok=True)
os.makedirs(ref_dir, exist_ok=True)
ref_bin = os.path.join(ref_dir, "app")
subprocess.run([pionc, "build", "--release", "--jobs", "1", "-o", ref_bin, adir],
               env=dict(base_env, PION_CACHE_DIR=cas_ref), check=True)
ref_bytes = open(ref_bin, "rb").read()

def pkg_records(root):
    d = os.path.join(root, "usig")
    return {name: open(os.path.join(d, name), "rb").read() for name in os.listdir(d) if name.endswith(".rec")}
ref_records = pkg_records(cas_ref)
if [len(re.findall(rb"\nQIfn:fl_m0\w*::stripe_", r)) >= 8 for r in ref_records.values()] != [True]:
    raise SystemExit(f"FAIL [E.5]: no record of what the groups asked: {ref_records}")

def direct_children(ppid):
    out = subprocess.check_output(["ps", "-eo", "pid=,ppid="], text=True)
    res = []
    for ln in out.splitlines():
        parts = ln.split()
        if len(parts) == 2 and parts[1].isdigit() and int(parts[1]) == ppid:
            res.append(int(parts[0]))
    return res

direct = (platform.system(), platform.machine().lower()) in {
    ("Linux", "x86_64"), ("Darwin", "arm64")
} and base_env.get("PION_NO_DIRECT_OBJ") != "1"
modes = ["kill_one", "kill_all"]
if direct:
    modes.append("kill_slice")
    metrics = os.path.join(tmp_dir, "fl_slice.jsonl")
    cas_slice = os.path.join(tmp_dir, "cas_fl_slice")
    parallel = os.path.join(tmp_dir, "fl_slice")
    os.mkdir(parallel)
    binary = os.path.join(parallel, "app")
    subprocess.run([pionc, "build", "--release", "--jobs", "4", "-o", binary, adir],
                   env=dict(base_env, PION_CACHE_DIR=cas_slice,
                            PION_WS_QBE_OVERLAP_MIN_BYTES="1", PION_SCALE_METRICS_OUT=metrics),
                   timeout=30, check=True)
    with open(metrics) as f:
        rows = [json.loads(line) for line in f if line.strip()]
    if not any(r.get("phase") == "ws_dag" and r.get("dag_qbe_overlapped", 0) > 0 for r in rows):
        raise SystemExit("FAIL [E.5-slice]: missing QBE overlap")
    if open(binary, "rb").read() != ref_bytes:
        raise SystemExit("FAIL [E.5-slice]: --jobs 1/4 binary mismatch")
    if pkg_records(cas_slice) != ref_records:
        raise SystemExit("FAIL [E.5-slice]: --jobs 1/4 package record mismatch")

for mode in modes:
    cas = os.path.join(tmp_dir, f"cas_fl_{mode}")
    out_dir = os.path.join(tmp_dir, f"fl_{mode}")
    os.makedirs(cas, exist_ok=True)
    os.makedirs(out_dir, exist_ok=True)
    out_bin = os.path.join(out_dir, "app")
    ready = os.path.join(out_dir, "ready.fifo")
    os.mkfifo(ready)
    # A shared FIFO can leave a second Darwin reader blocked after close.
    # Pre-create one per possible first task (core, mids, app). Keep both
    # ends open so neither early workers nor a kill_all can block the test.
    with open(ready, "r+b", buffering=0) as events, ExitStack() as gates:
        for idx in range(len(mids) + 2):
            release = os.path.join(out_dir, str(idx))
            os.mkfifo(release)
            gates.enter_context(open(release, "r+b", buffering=0))
            # Unlink before close so late opens pass the barrier too.
            gates.callback(os.unlink, release)
        env = dict(base_env, PION_CACHE_DIR=cas)
        if mode == "kill_slice":
            # Stop the emitting worker before final acceptance. Wait for the
            # parent's first completed speculative object before killing it.
            obj_fifo = os.path.join(out_dir, "object.fifo")
            os.mkfifo(obj_fifo)
            objects = gates.enter_context(open(obj_fifo, "r+b", buffering=0))
            env.update(PION_TEST_SLICE_QBE_BARRIER=out_dir, PION_WS_QBE_OVERLAP_MIN_BYTES="1")
        else:
            env.update(PION_TEST_FORK_POOL_BARRIER=out_dir)
        proc = subprocess.Popen(
            [pionc, "build", "--release", "--jobs", str(expected), "-o", out_bin, adir],
            env=env,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
        )
        try:
            # The 16 ready mids fill every slot, even on hosts with >2 CPUs.
            deadline = time.monotonic() + 10
            data = b""
            count = 1 if mode == "kill_slice" else expected
            while data.count(b"\n") < count:
                remaining = deadline - time.monotonic()
                if remaining <= 0 or not select.select([events], [], [], remaining)[0]:
                    raise SystemExit(f"FAIL [E.5-{mode}]: worker barrier timeout: {data!r}")
                data += events.read(4096)
            if mode == "kill_slice":
                if not select.select([objects], [], [], 10)[0]:
                    raise SystemExit("FAIL [E.5-slice]: no QBE object before package acceptance")
                obj = objects.readline().decode().strip()
                if os.path.exists(obj):
                    raise SystemExit(f"FAIL [E.5-slice]: premature publication of {obj}")
            workers = {int(line) for line in data.splitlines()}
            if len(workers) != count or min(workers) <= 0 or not workers.issubset(direct_children(proc.pid)):
                raise SystemExit(f"FAIL [E.5-{mode}]: invalid fork worker PIDs: {workers}")
            targets = {min(workers)} if mode == "kill_one" else workers
            for kpid in targets:
                os.kill(kpid, signal.SIGKILL)
            killed = len(targets)
            gates.close()
            out, err = proc.communicate(timeout=30)
        finally:
            if proc.poll() is None:
                gates.close()
                proc.kill()
                proc.wait()
    if proc.returncode != 0:
        raise SystemExit(f"FAIL [E.5-{mode}]: rc={proc.returncode} (killed={killed})\n{out}\n{err}")
    if open(out_bin, "rb").read() != ref_bytes:
        raise SystemExit(f"FAIL [E.5-{mode}]: output binary differs from --jobs 1 reference after recovery")
    if pkg_records(cas) != ref_records:
        raise SystemExit(f"FAIL [E.5-{mode}]: package record differs from --jobs 1 reference after recovery")
    if mode == "kill_slice":
        for sub in ("ws_stage", "ssa_tmp"):
            root = os.path.join(cas, sub)
            if any(os.path.isdir(os.path.join(root, name)) for name in os.listdir(root)):
                raise SystemExit(f"FAIL [E.5-slice]: leftover stage in {root}")
        def objs(root):
            d = os.path.join(root, "obj")
            return {name: open(os.path.join(d, name), "rb").read()
                    for name in os.listdir(d) if name.endswith(".o")}
        if objs(cas) != objs(cas_ref):
            raise SystemExit("FAIL [E.5-slice]: recovered CAS objects differ from serial build")
    # A surviving orphan would have a different PPID after the parent exits.
    leftover_kids = direct_children(proc.pid)
    for pid in workers:
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            continue
        leftover_kids.append(pid)
    if leftover_kids:
        raise SystemExit(f"FAIL [E.5-{mode}]: leftover child processes: {leftover_kids}")
    print(f"  [E.5-{mode}] SIGKILLed {killed} worker(s) -> recovered cleanly, byte-identical binary, 0 leftovers")
PY

# E.6: Linux PID 1 namespace (unshare --user --map-current-user --pid --fork --mount-proc):
# verify parallel fork pool and grouped slice tests run cleanly as PID 1 without exit 86 or fallback.
if [ "$(uname -s)" = Linux ] && command -v unshare >/dev/null 2>&1 \
    && unshare --user --map-current-user --pid --fork --mount-proc true >/dev/null 2>&1; then
  CAS_PID1="$TMP_DIR/cas_pid1"
  METRICS_PID1="$TMP_DIR/pid1_ws.jsonl"
  mkdir -p "$CAS_PID1" "$TMP_DIR/pid1_bin"
  e2e_seed_ccver "$CAS_PID1"
  env -u PION_WS_PAR_MIN_PKG_BYTES -u PION_WS_PAR_MAX_ANC_BYTES \
      -u PION_TEST_WS_PRE_PUBLISH_BARRIER -u PION_NO_FORK_EMIT \
      PION_CACHE_DIR="$CAS_PID1" PION_SCALE_METRICS_OUT="$METRICS_PID1" \
      unshare --user --map-current-user --pid --fork --mount-proc \
      "$PIONC" build --release --jobs 2 -o "$TMP_DIR/pid1_bin/app" "$WS_FP/fp_app"
  cmp -s "$TMP_DIR/fp_j1/app" "$TMP_DIR/pid1_bin/app"
  python3 -S - "$METRICS_PID1" <<'PY'
import json, os, sys
if (os.cpu_count() or 1) >= 2:
    with open(sys.argv[1], "r", encoding="utf-8") as f:
        rows = [json.loads(line) for line in f if line.strip()]
    ws = [r for r in rows if r.get("phase") == "ws_dag"]
    assert ws, "FAIL [E.6]: missing ws_dag metrics row"
    assert ws[0].get("serial_fallback_reason") == "none", f"FAIL [E.6]: {ws[0]}"
    assert ws[0].get("dag_worker_dispatched", 0) >= 8, f"FAIL [E.6]: {ws[0]}"
PY
  WS_PID1_T="$TMP_DIR/ws_pid1_slices"
  mkdir -p "$WS_PID1_T/src" "$TMP_DIR/cas_pid1_t"
  e2e_seed_ccver "$TMP_DIR/cas_pid1_t"
  wf > "$WS_PID1_T/pion.toml" <<'EOF'
[package]
name = "pid1_slices"
version = "0.1.0"
EOF
  python3 -S - "$WS_PID1_T/src" <<'PY'
import os, sys
d = sys.argv[1]
for i in range(96):
    with open(os.path.join(d, f"f{i}.pion"), "w") as f:
        f.write(f"pub fn f{i}() -> Int {{ {i} }}\n")
with open(os.path.join(d, "main_test.pion"), "w") as f:
    f.write('test "pid1_slices" { assert(f0() + f95() == 95, "sum") }\n')
PY
  PION_NO_TEST_CACHE=1 PION_CACHE_DIR="$TMP_DIR/cas_pid1_t" \
      unshare --user --map-current-user --pid --fork --mount-proc \
      "$PIONC" test --jobs 2 "$WS_PID1_T"
  echo "  [E.6] Linux PID 1 namespace build & grouped slice test --jobs 2: OK"
else
  echo "  [E.6] Linux PID 1 namespace unshare unavailable: SKIPPED"
fi

echo "Contract E (persistent CoW fork pool native+Wasm32 dispatch + byte-identical parity + min-topo & E_PRIVATE_SYMBOL determinism + SIGKILL 1/all fault recovery): OK"
}

# The second half of e2e_pair: about as long as workspace_cases (on Darwin
# the two halves run side by side; elsewhere one after the other).
d4_cases() {
# Contract D.4: Overlapped QBE slot-reservation & fail-open progress stress regression.
# Exercises a mixed worker-worthy (>52 KB, >256 KiB SSA) + in-process fallback
# (<52 KB) DAG across repeated cold-CAS runs to catch the livelock where
# `maybe_spawn_qbe_workers` reaps the last pkg worker (`pkg_in_flight == 0`),
# fills all `max_workers` slots with QBE batches, and a fallback package hits `continue`.
WS_QOV_LL="$TMP_DIR/ws_qov_livelock"
python3 -S - "$WS_QOV_LL" <<'PY'
import os, sys
root = sys.argv[1]
def write_pkg(name, deps, n_fns, compact=False, pad=0):
    pdir = os.path.join(root, name)
    os.makedirs(os.path.join(pdir, "src"), exist_ok=True)
    with open(os.path.join(pdir, "pion.toml"), "w") as f:
        f.write(f'[package]\nname = "{name}"\nversion = "0.1.0"\n')
        if deps:
            f.write("\n[dependencies]\n")
            for d in deps:
                f.write(f'{d} = {{ path = "../{d}" }}\n')
    with open(os.path.join(pdir, "src", f"{name}.pion"), "w") as f:
        for d in deps:
            f.write(f'import "{d}" as {d}\n')
        if pad > 0:
            f.write("// " + ("p" * pad) + "\n")
        for i in range(n_fns):
            if compact:
                f.write(
                    f'pub fn f{i}(x:Int)->Int{{let a=(x+{i+3})&1073741823;'
                    f'let b=((a*3)^{i*7+1})&1073741823;'
                    f'let c=if (b&1)==0{{a+b}}else{{a-b}};'
                    f'let d=if (c&2)==0{{(c*5)^a}}else{{(c*7)^b}};'
                    f'let e=if (d&4)==0{{(d*11)^c}}else{{(d*13)^b}};'
                    f'(e+{i})&1073741823}}\n'
                )
            else:
                f.write(f'pub fn f{i}(x : Int) -> Int {{\n')
                f.write(f'  let a = (x + {i + 3}) & 0x3fffffff\n')
                f.write(f'  let b = ((a * 3) ^ {i * 7 + 1}) & 0x3fffffff\n')
                f.write(f'  let c = if (b & 1) == 0 {{ a + b }} else {{ a - b }}\n')
                f.write(f'  let d = if (c & 2) == 0 {{ (c * 5) ^ a }} else {{ (c * 7) ^ b }}\n')
                f.write(f'  let e = if (d & 4) == 0 {{ (d * 11) ^ c }} else {{ (d * 13) ^ b }}\n')
                f.write(f'  (e + {i}) & 0x3fffffff\n')
                f.write('}\n')
        call_d = f'{deps[0]}::entry(x)' if deps else 'x'
        if n_fns > 0:
            f.write(f'pub fn entry(x : Int) -> Int {{ f{n_fns - 1}({call_d}) }}\n')
        else:
            f.write(f'pub fn entry(x : Int) -> Int {{ ({call_d} + 1) & 0x3fffffff }}\n')

write_pkg("g0", [], 145, compact=False, pad=12000)
write_pkg("g1", [], 155, compact=False, pad=10000)
write_pkg("fb0", ["g0"], 230, compact=True)
write_pkg("t0", ["g0"], 0)
write_pkg("m0", ["g1"], 150, compact=False, pad=12000)
write_pkg("m1", ["g1"], 150, compact=False, pad=12000)

adir = os.path.join(root, "app")
os.makedirs(os.path.join(adir, "src"), exist_ok=True)
with open(os.path.join(adir, "pion.toml"), "w") as f:
    f.write('[package]\nname = "app"\nversion = "0.1.0"\n\n[dependencies]\n')
    for d in ("fb0", "t0", "m0", "m1"):
        f.write(f'{d} = {{ path = "../{d}" }}\n')
with open(os.path.join(adir, "src", "main.pion"), "w") as f:
    for d in ("fb0", "t0", "m0", "m1"):
        f.write(f'import "{d}" as {d}\n')
    f.write('pub fn main(world : World) -> Int {\n')
    f.write('  let a = fb0::entry(1) + t0::entry(2) + m0::entry(3) + m1::entry(4)\n')
    f.write('  io_println(world, (a & 0x3fffffff).to_string())\n  0\n}\n')
PY

CAS_QOV_LL1="$TMP_DIR/cas_qov_ll1"
mkdir -p "$CAS_QOV_LL1"
e2e_seed_ccver "$CAS_QOV_LL1"
env -u LIBRARY_PATH PION_CACHE_DIR="$CAS_QOV_LL1" PION_WS_PAR_MIN_PKG_BYTES=52000 "$PIONC" build --release --jobs 1 -o "$TMP_DIR/qov_ll_j1" "$WS_QOV_LL/app"
QOV_LL_REF="$("$TMP_DIR/qov_ll_j1")"

python3 -S - "$PIONC" "$WS_QOV_LL/app" "$TMP_DIR" "$QOV_LL_REF" <<'PY'
import json, os, platform, subprocess, sys
pionc, app_dir, tmp_dir, ref_out = sys.argv[1:5]
cpus = os.cpu_count() or 1
sys_name = platform.system()
mach = platform.machine().lower()
qbe_target = os.environ.get("PION_TARGET", "")
if not qbe_target:
    if sys_name == "Darwin" and mach in ("arm64", "aarch64"):
        qbe_target = "arm64_apple"
    elif sys_name == "Linux" and mach in ("x86_64", "amd64"):
        qbe_target = "amd64_sysv"
expect_qbe_overlap = (
    cpus >= 2
    and qbe_target in ("arm64_apple", "amd64_sysv")
    and os.environ.get("PION_NO_DIRECT_OBJ") != "1"
)
for tag, jobs, trials in (("j2", 2, 3), ("j4", 4, 2)):
    for t in range(1, trials + 1):
        cas_dir = os.path.join(tmp_dir, f"cas_qov_ll_{tag}_{t}")
        os.makedirs(cas_dir, exist_ok=True)
        out_bin = os.path.join(tmp_dir, f"qov_ll_{tag}_{t}")
        metrics = os.path.join(tmp_dir, f"qov_ll_{tag}_{t}.jsonl")
        env = dict(os.environ)
        env["PION_CACHE_DIR"] = cas_dir
        if sys_name == "Darwin" and tag == "j2" and t == 1:
            env["LIBRARY_PATH"] = "/usr/local/lib"
        if cpus >= 2:
            env["PION_STRICT_PARALLEL"] = "1"
        env["PION_WS_PAR_MIN_PKG_BYTES"] = "52000"
        env["PION_WS_QBE_OVERLAP_MIN_BYTES"] = "1"
        env["PION_SCALE_METRICS_OUT"] = metrics
        try:
            proc = subprocess.run(
                [pionc, "build", "--release", "--jobs", str(jobs), "-o", out_bin, app_dir],
                env=env,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                timeout=30,
            )
        except subprocess.TimeoutExpired:
            raise SystemExit(f"FAIL [D.4-{tag}-{t}]: timed out (DAG/QBE livelock regression)")
        if proc.returncode != 0:
            raise SystemExit(f"FAIL [D.4-{tag}-{t}]: rc={proc.returncode}\n{proc.stdout}\n{proc.stderr}")
        got = subprocess.check_output([out_bin], text=True).strip()
        if got != ref_out:
            raise SystemExit(f"FAIL [D.4-{tag}-{t}]: output mismatch {got!r} != {ref_out!r}")
        with open(metrics, "r", encoding="utf-8") as f:
            rows = [json.loads(line) for line in f if line.strip()]
        ws_rows = [r for r in rows if r.get("phase") == "ws_dag"]
        if not ws_rows:
            raise SystemExit(f"FAIL [D.4-{tag}-{t}]: missing ws_dag metrics row")
        m = ws_rows[0]
        if cpus >= 2:
            if m.get("serial_fallback_reason") != "none":
                raise SystemExit(f"FAIL [D.4-{tag}-{t}]: unexpected fallback {m.get('serial_fallback_reason')!r}")
            if m.get("dag_worker_dispatched", 0) < 1:
                raise SystemExit(f"FAIL [D.4-{tag}-{t}]: expected dag_worker_dispatched >= 1, got {m.get('dag_worker_dispatched')}")
            if m.get("dag_parent_small", 0) < 1:
                raise SystemExit(f"FAIL [D.4-{tag}-{t}]: expected dag_parent_small >= 1, got {m.get('dag_parent_small')}")
        if expect_qbe_overlap and m.get("dag_qbe_overlapped", 0) < 1:
            raise SystemExit(f"FAIL [D.4-{tag}-{t}]: expected dag_qbe_overlapped >= 1, got {m.get('dag_qbe_overlapped')}")
PY
assert_cas_parity "D.4-qbe-overlap-livelock-j2" "$CAS_QOV_LL1" "$TMP_DIR/cas_qov_ll_j2_1"
assert_cas_parity "D.4-qbe-overlap-livelock-j4" "$CAS_QOV_LL1" "$TMP_DIR/cas_qov_ll_j4_1"
if [ "$(uname -s)" = "Darwin" ]; then
  # Overlap the three independent build-runtime.sh invocations with the D.4 macOS checks.
  CC_NO_ENV="$TMP_DIR/cc_no_deploy_env.sh"
  wf > "$CC_NO_ENV" <<'EOF'
#!/bin/sh
unset MACOSX_DEPLOYMENT_TARGET
exec /usr/bin/clang "$@"
EOF
  chmod +x "$CC_NO_ENV"
  RT_MAC14="$TMP_DIR/libpionrt_mac14.a"
  RT_MAC1351_A="$TMP_DIR/libpionrt_mac1351_a.a"
  RT_MAC1351_B="$TMP_DIR/libpionrt_mac1351_b.a"
  RT_PIDS=""
  CC="$CC_NO_ENV" MACOSX_DEPLOYMENT_TARGET=14.0 sh "$ROOT_DIR/scripts/build-runtime.sh" --no-size-gate --rt-lib "$RT_MAC14" >"$TMP_DIR/rt_mac14.log" 2>&1 &
  RT_PID_14=$!
  RT_PIDS="$RT_PID_14"
  CC=/usr/bin/clang MACOSX_DEPLOYMENT_TARGET="13.5.1" sh "$ROOT_DIR/scripts/build-runtime.sh" --no-size-gate --rt-lib "$RT_MAC1351_A" >"$TMP_DIR/rt_mac1351_a.log" 2>&1 &
  RT_PID_A=$!
  RT_PIDS="$RT_PIDS $RT_PID_A"
  CC=/usr/bin/clang MACOSX_DEPLOYMENT_TARGET="$(printf '\n 13.5.1 \n14.0')" sh "$ROOT_DIR/scripts/build-runtime.sh" --no-size-gate --rt-lib "$RT_MAC1351_B" >"$TMP_DIR/rt_mac1351_b.log" 2>&1 &
  RT_PID_B=$!
  RT_PIDS="$RT_PIDS $RT_PID_B"
  rt_cleanup() {
    for _rp in $RT_PIDS; do
      kill "$_rp" 2>/dev/null || true
    done
    for _rp in $RT_PIDS; do
      wait "$_rp" 2>/dev/null || true
    done
  }
  trap 'rt_cleanup; rm -rf "$TMP_DIR"' EXIT
  trap 'rt_cleanup; exit 1' HUP INT TERM

  CAS_MAC_N1="$TMP_DIR/cas_mac_nodir_nolib"
  CAS_MAC_N2="$TMP_DIR/cas_mac_nodir_lib"
  mkdir -p "$CAS_MAC_N1" "$CAS_MAC_N2"
  e2e_seed_ccver "$CAS_MAC_N1"
  e2e_seed_ccver "$CAS_MAC_N2"
  env -u LIBRARY_PATH MACOSX_DEPLOYMENT_TARGET=13.0 PION_NO_DIRECT_OBJ=1 PION_CACHE_DIR="$CAS_MAC_N1" \
    "$PIONC" build --release --jobs 1 -o "$TMP_DIR/mac_nodir_1" "$WS_QOV_LL/app"
  env LIBRARY_PATH=/usr/local/lib MACOSX_DEPLOYMENT_TARGET=13.0 PION_NO_DIRECT_OBJ=1 PION_CACHE_DIR="$CAS_MAC_N2" \
    "$PIONC" build --release --jobs 2 -o "$TMP_DIR/mac_nodir_2" "$WS_QOV_LL/app"
  assert_cas_parity "D.4-macos-nodir-deploy-target-libpath" "$CAS_MAC_N1" "$CAS_MAC_N2"

  # R2 P1: `--emit-obj` (direct QBE) vs `--emit-asm --emit-obj` (assembler) must use distinct CAS keys
  # and cross hot-hit into the assembler CAS must still emit the direct QBE object byte-for-byte.
  MAC_SF="$TMP_DIR/mac_obj_mode.pion"
  wf > "$MAC_SF" <<'EOF'
pub fn main() -> Int { 42 }
EOF
  CAS_MAC_OBJ_DIR="$TMP_DIR/cas_mac_obj_dir"
  CAS_MAC_OBJ_ASM="$TMP_DIR/cas_mac_obj_asm"
  mkdir -p "$CAS_MAC_OBJ_DIR" "$CAS_MAC_OBJ_ASM"
  e2e_seed_ccver "$CAS_MAC_OBJ_DIR"
  e2e_seed_ccver "$CAS_MAC_OBJ_ASM"
  env -u PION_NO_DIRECT_OBJ MACOSX_DEPLOYMENT_TARGET=13.0 PION_CACHE_DIR="$CAS_MAC_OBJ_DIR" \
    "$PIONC" build --release --emit-obj "$TMP_DIR/mac_dir.o" "$MAC_SF"
  env -u PION_NO_DIRECT_OBJ MACOSX_DEPLOYMENT_TARGET=13.0 PION_CACHE_DIR="$CAS_MAC_OBJ_ASM" \
    "$PIONC" build --release --emit-asm "$TMP_DIR/mac_asm.s" --emit-obj "$TMP_DIR/mac_asm.o" "$MAC_SF"
  env -u PION_NO_DIRECT_OBJ MACOSX_DEPLOYMENT_TARGET=13.0 PION_CACHE_DIR="$CAS_MAC_OBJ_ASM" \
    "$PIONC" build --release --emit-obj "$TMP_DIR/mac_cross.o" "$MAC_SF"
  python3 -S - "$CAS_MAC_OBJ_DIR" "$CAS_MAC_OBJ_ASM" "$TMP_DIR/mac_dir.o" "$TMP_DIR/mac_cross.o" <<'PY'
import glob, hashlib, os, sys
c_dir, c_asm, o_dir, o_cross = sys.argv[1:5]
k_dir = sorted(os.path.basename(p) for p in glob.glob(os.path.join(c_dir, "obj", "*.o")))
k_asm = sorted(os.path.basename(p) for p in glob.glob(os.path.join(c_asm, "obj", "*.o")))
if len(k_dir) != 1 or len(k_asm) != 2 or k_dir[0] not in k_asm:
    raise SystemExit(f"FAIL [D.4-macos-emit-asm-cas-key]: expected 1 direct key and 2 distinct keys in shared CAS, got dir={k_dir} asm={k_asm}")
h_dir = hashlib.sha256(open(o_dir, "rb").read()).hexdigest()
h_cross = hashlib.sha256(open(o_cross, "rb").read()).hexdigest()
if h_dir != h_cross:
    raise SystemExit(f"FAIL [D.4-macos-emit-asm-cross-hit]: {h_dir} != {h_cross}")
PY

  # R2 P2: MACOSX_DEPLOYMENT_TARGET < 11.0 clamps uniformly to 11.0 on arm64_apple across QBE and cc1as/cc.
  CAS_MAC_FLOOR="$TMP_DIR/cas_mac_floor"
  mkdir -p "$CAS_MAC_FLOOR"
  e2e_seed_ccver "$CAS_MAC_FLOOR"
  env -u PION_NO_DIRECT_OBJ MACOSX_DEPLOYMENT_TARGET=10.15 PION_CACHE_DIR="$CAS_MAC_FLOOR" \
    "$PIONC" build --release --emit-obj "$TMP_DIR/mac_floor_qbe.o" "$MAC_SF"
  env PION_NO_DIRECT_OBJ=1 MACOSX_DEPLOYMENT_TARGET=10.15 PION_CACHE_DIR="$CAS_MAC_FLOOR" \
    "$PIONC" build --release --emit-obj "$TMP_DIR/mac_floor_as.o" "$MAC_SF"
  for obj in "$TMP_DIR/mac_floor_qbe.o" "$TMP_DIR/mac_floor_as.o"; do
    if ! otool -l "$obj" | grep -q "minos 11.0"; then
      echo "FAIL [D.4-macos-arm64-floor]: expected minos 11.0 in $obj" >&2
      otool -l "$obj" | grep -A 4 LC_BUILD_VERSION >&2 || true
      exit 1
    fi
  done

  # R3 P1: Patch-level MACOSX_DEPLOYMENT_TARGET (13.5.1 vs 13.5.2) must be preserved
  # across direct ld, CC cold build, and CC hot build with distinct bin/ CAS keys.
  CAS_MAC_PATCH_LD="$TMP_DIR/cas_mac_patch_ld"
  CAS_MAC_PATCH_CC="$TMP_DIR/cas_mac_patch_cc"
  CAS_MAC_PATCH_CC_COLD="$TMP_DIR/cas_mac_patch_cc_cold"
  mkdir -p "$CAS_MAC_PATCH_LD" "$CAS_MAC_PATCH_CC" "$CAS_MAC_PATCH_CC_COLD"
  e2e_seed_ccver "$CAS_MAC_PATCH_LD"
  e2e_seed_ccver "$CAS_MAC_PATCH_CC"
  e2e_seed_ccver "$CAS_MAC_PATCH_CC_COLD"
  env -u CC -u LIBRARY_PATH MACOSX_DEPLOYMENT_TARGET=13.5.1 PION_CACHE_DIR="$CAS_MAC_PATCH_LD" \
    "$PIONC" build --release -o "$TMP_DIR/mac_p1351_ld" "$MAC_SF"
  env -u LIBRARY_PATH CC=/usr/bin/cc MACOSX_DEPLOYMENT_TARGET=13.5.1 PION_CACHE_DIR="$CAS_MAC_PATCH_CC" \
    "$PIONC" build --release -o "$TMP_DIR/mac_p1351_cc" "$MAC_SF"
  env -u LIBRARY_PATH CC=/usr/bin/cc MACOSX_DEPLOYMENT_TARGET=13.5.2 PION_CACHE_DIR="$CAS_MAC_PATCH_CC" \
    "$PIONC" build --release -o "$TMP_DIR/mac_p1352_cc_hot" "$MAC_SF"
  env -u LIBRARY_PATH CC=/usr/bin/cc MACOSX_DEPLOYMENT_TARGET=13.5.2 PION_CACHE_DIR="$CAS_MAC_PATCH_CC_COLD" \
    "$PIONC" build --release -o "$TMP_DIR/mac_p1352_cc_cold" "$MAC_SF"
  for pair in "$TMP_DIR/mac_p1351_ld:13.5.1" "$TMP_DIR/mac_p1351_cc:13.5.1" "$TMP_DIR/mac_p1352_cc_hot:13.5.2" "$TMP_DIR/mac_p1352_cc_cold:13.5.2"; do
    bin="${pair%:*}"
    want="${pair#*:}"
    if ! otool -l "$bin" | grep -q "minos $want"; then
      echo "FAIL [D.4-macos-patch-minos]: expected minos $want in $bin" >&2
      otool -l "$bin" | grep -A 4 LC_BUILD_VERSION >&2 || true
      exit 1
    fi
  done
  python3 -S - "$CAS_MAC_PATCH_CC" <<'PY'
import glob, os, sys
bins = sorted(os.path.basename(p) for p in glob.glob(os.path.join(sys.argv[1], "bin", "*")))
if len(bins) != 2:
    raise SystemExit(f"FAIL [D.4-macos-patch-bin-keys]: expected 2 distinct bin/ keys for 13.5.1 vs 13.5.2, got {bins}")
PY

  # Default host-derived deployment target (unset MACOSX_DEPLOYMENT_TARGET) must
  # truncate host patch version to `major.minor`, and `scripts/build-runtime.sh`
  # must honor `MACOSX_DEPLOYMENT_TARGET` without `ld` version mismatch warnings.
  HOST_MIN_VER="$(sw_vers -productVersion | awk -F. '{maj=$1+0; min=($2==""?0:$2+0); if (maj < 11) print "11.0"; else printf "%d.%d\n", maj, min}')"
  CAS_MAC_DEF="$TMP_DIR/cas_mac_default"
  mkdir -p "$CAS_MAC_DEF"
  e2e_seed_ccver "$CAS_MAC_DEF"
  env -u MACOSX_DEPLOYMENT_TARGET -u CC -u LIBRARY_PATH PION_CACHE_DIR="$CAS_MAC_DEF" \
    "$PIONC" build --release -o "$TMP_DIR/mac_default_bin" "$MAC_SF"
  if ! otool -l "$TMP_DIR/mac_default_bin" | grep -Eq "minos ${HOST_MIN_VER}($|[[:space:]])"; then
    echo "FAIL [D.4-macos-default-major-minor]: expected minos ${HOST_MIN_VER} in $TMP_DIR/mac_default_bin" >&2
    otool -l "$TMP_DIR/mac_default_bin" | grep -A 4 LC_BUILD_VERSION >&2 || true
    exit 1
  fi
  # Use a CC wrapper that clears MACOSX_DEPLOYMENT_TARGET in the child compiler
  # so this check genuinely catches omitting `-mmacosx-version-min` in build-runtime.sh.
  RT_RC=0
  wait "$RT_PID_14" || RT_RC=$?
  if [ "$RT_RC" -ne 0 ]; then
    cat "$TMP_DIR/rt_mac14.log" >&2
    exit "$RT_RC"
  fi
  if ! otool -l "$RT_MAC14" | grep -Eq "minos 14\.0($|[[:space:]])"; then
    echo "FAIL [D.4-macos-rt-deploy-target]: expected minos 14.0 in $RT_MAC14" >&2
    otool -l "$RT_MAC14" | grep -A 4 LC_BUILD_VERSION >&2 || true
    exit 1
  fi
  # Padded / multiline MACOSX_DEPLOYMENT_TARGET must produce byte-identical archive
  # to clean value (proving whole-string normalization and normalized flag probes).
  # Use real /usr/bin/clang (without clearing MACOSX_DEPLOYMENT_TARGET) so this
  # catches any unnormalized env leak into compiler flag probes as well.
  RT_RC=0
  wait "$RT_PID_A" || RT_RC=$?
  if [ "$RT_RC" -ne 0 ]; then
    cat "$TMP_DIR/rt_mac1351_a.log" >&2
    exit "$RT_RC"
  fi
  RT_RC=0
  wait "$RT_PID_B" || RT_RC=$?
  if [ "$RT_RC" -ne 0 ]; then
    cat "$TMP_DIR/rt_mac1351_b.log" >&2
    exit "$RT_RC"
  fi
  RT_PIDS=""
  if ! cmp -s "$RT_MAC1351_A" "$RT_MAC1351_B"; then
    echo "FAIL [D.4-macos-rt-ws-parity]: padded/multiline MACOSX_DEPLOYMENT_TARGET diverged from clean 13.5.1" >&2
    ls -l "$RT_MAC1351_A" "$RT_MAC1351_B" >&2
    exit 1
  fi
  CAS_MAC14_RT="$TMP_DIR/cas_mac14_rt"
  mkdir -p "$CAS_MAC14_RT"
  e2e_seed_ccver "$CAS_MAC14_RT"
  MAC14_WARN_LOG="$TMP_DIR/mac14_link.log"
  env -u CC -u LIBRARY_PATH MACOSX_DEPLOYMENT_TARGET=14.0 PION_RT_LIB="$RT_MAC14" PION_CACHE_DIR="$CAS_MAC14_RT" \
    "$PIONC" build --release -o "$TMP_DIR/mac14_rt_bin" "$MAC_SF" >"$MAC14_WARN_LOG" 2>&1
  if grep -q "built for newer" "$MAC14_WARN_LOG"; then
    echo "FAIL [D.4-macos-rt-no-ld-warn]: unexpected ld macOS version mismatch warning" >&2
    cat "$MAC14_WARN_LOG" >&2
    exit 1
  fi
fi

}

# Run independent fixture groups with bounded concurrency (each gets its own
# TMP_DIR and PION_CACHE_DIR). POSIX sh only; strict exit-code & log collection.
usable_cpus() {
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
    nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo 1
  fi
}

run_groups() {
  if [ -n "${PION_E2E_GROUP_JOBS:-}" ]; then
    _rg_max="$PION_E2E_GROUP_JOBS"
  elif [ "$(uname -s)" = Darwin ]; then
    _rg_cpus="$(usable_cpus)"
    _rg_max=4
    [ "$_rg_cpus" -lt "$_rg_max" ] && _rg_max="$_rg_cpus"
  else
    _rg_cpus="$(usable_cpus)"
    if [ "$_rg_cpus" -ge 6 ]; then
      _rg_max=3
    else
      _rg_max=2
    fi
    [ "$_rg_cpus" -lt "$_rg_max" ] && _rg_max="$_rg_cpus"
  fi
  [ "$_rg_max" -ge 1 ] || _rg_max=1
  if [ "$_rg_max" -eq 1 ]; then
    for _rg_fn in "$@"; do
      _rg_dir="$TMP_DIR/grp_${_rg_fn}"
      mkdir -p "$_rg_dir/cas"
      e2e_seed_ccver "$_rg_dir/cas"
      (
        TMP_DIR="$_rg_dir"
        export PION_CACHE_DIR="$_rg_dir/cas"
        "$_rg_fn"
      )
    done
    return 0
  fi
  _rg_pids=""
  _rg_names=""
  _rg_running=0
  _rg_rc=0
  _rg_cleanup() {
    for _p in $_rg_pids; do
      kill "$_p" 2>/dev/null || true
    done
    for _p in $_rg_pids; do
      wait "$_p" 2>/dev/null || true
    done
  }
  trap '_rg_cleanup; rm -rf "$TMP_DIR"' EXIT
  trap '_rg_cleanup; exit 1' HUP INT TERM
  _rg_reap_one() {
    set -- $_rg_pids
    _r_pid="$1"
    shift
    _rg_pids="$*"
    set -- $_rg_names
    _r_name="$1"
    shift
    _rg_names="$*"
    _r_st=0
    wait "$_r_pid" || _r_st=$?
    _rg_running=$((_rg_running - 1))
    if [ -f "$TMP_DIR/grp_${_r_name}.log" ]; then
      cat "$TMP_DIR/grp_${_r_name}.log"
    fi
    _r_code="$(cat "$TMP_DIR/grp_${_r_name}.rc" 2>/dev/null || echo missing)"
    if [ "$_r_st" -ne 0 ] || [ "$_r_code" != "0" ]; then
      echo "FAIL: ws_parallel_build group $_r_name (wait=$_r_st, status=$_r_code)" >&2
      _rg_rc=1
    fi
  }
  for _rg_fn in "$@"; do
    while [ "$_rg_running" -ge "$_rg_max" ]; do
      _rg_reap_one
    done
    _rg_dir="$TMP_DIR/grp_${_rg_fn}"
    mkdir -p "$_rg_dir/cas"
    e2e_seed_ccver "$_rg_dir/cas"
    (
      set -eu
      TMP_DIR="$_rg_dir"
      export PION_CACHE_DIR="$_rg_dir/cas"
      _rg_rc_file="${_rg_dir}.rc"
      trap 'echo $? > "$_rg_rc_file"' EXIT
      trap 'exit 1' HUP INT TERM
      ( "$_rg_fn" )
    ) >"$TMP_DIR/grp_${_rg_fn}.log" 2>&1 &
    _rg_pids="${_rg_pids:+$_rg_pids }$!"
    _rg_names="${_rg_names:+$_rg_names }$_rg_fn"
    _rg_running=$((_rg_running + 1))
  done
  while [ "$_rg_running" -gt 0 ]; do
    _rg_reap_one
  done
  trap 'rm -rf "$TMP_DIR"' EXIT
  trap - HUP INT TERM
  return "$_rg_rc"
}

run_groups workspace_cases hermetic_cases d4_cases ws_aux_cases fork_pool_cases c10_and_d23_cases c_sources_and_ssa_cases
echo "Contract D (overlapped QBE workers build/test CAS parity + zero .o on error + slot-reservation livelock + cold/warm CAS hermeticity & loc/syms parity + canonical topo & entry CAS isolation + dynamic non-direct-obj work-stealing + multi-process cold CAS & cwd-agnostic Wasm32 parity): OK"

echo "PASS: ws_parallel_build (Contract A, Contract B, Contract C, Contract D & Contract E)"
