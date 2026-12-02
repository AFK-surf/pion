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
LOCK_HOLDER_PID=""
cleanup() {
  if [ -n "$LOCK_HOLDER_PID" ]; then
    kill "$LOCK_HOLDER_PID" 2>/dev/null || true
    wait "$LOCK_HOLDER_PID" 2>/dev/null || true
  fi
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

cas_manifest() {
  _cdir="$1"
  python3 - "$_cdir" <<'PY'
import hashlib, os, sys
root = sys.argv[1]
rows = []
for sub in ("sig", "ssa", "obj"):
    d = os.path.join(root, sub)
    if not os.path.isdir(d):
        continue
    for fn in sorted(os.listdir(d)):
        if ".tmp." in fn:
            raise SystemExit(f"FAIL: leftover tmp file in CAS: {sub}/{fn}")
        p = os.path.join(d, fn)
        with open(p, "rb") as f:
            h = hashlib.sha256(f.read()).hexdigest()
        rows.append(f"{sub}/{fn} {h}")
print("\n".join(rows))
PY
}

assert_cas_parity() {
  _label="$1"
  _c1="$2"
  _c4="$3"
  _m1=$(cas_manifest "$_c1")
  _m4=$(cas_manifest "$_c4")
  if [ "$_m1" != "$_m4" ]; then
    echo "FAIL [$_label]: CAS manifest mismatch between --jobs 1 and --jobs 4" >&2
    printf '%s\n' "$_m1" > "$TMP_DIR/m1.txt"
    printf '%s\n' "$_m4" > "$TMP_DIR/m4.txt"
    diff -u "$TMP_DIR/m1.txt" "$TMP_DIR/m4.txt" >&2 || true
    exit 1
  fi
}

# --- Build diamond workspace fixture ---
WS_D="$TMP_DIR/ws_diamond"
mkdir -p "$WS_D/base/src" "$WS_D/left/src" "$WS_D/right/src" "$WS_D/app/src"
cat <<'EOF' > "$WS_D/base/pion.toml"
[package]
name = "base"
version = "0.1.0"
EOF
cat <<'EOF' > "$WS_D/base/src/lib.pion"
pub fn seed(x : Int) -> Int {
  x * 3 + 7
}
EOF
cat <<'EOF' > "$WS_D/left/pion.toml"
[package]
name = "left"
version = "0.1.0"

[dependencies]
b = { package = "base", path = "../base" }
EOF
cat <<'EOF' > "$WS_D/left/src/lib.pion"
import "b"

fn priv_adj(v : Int) -> Int {
  v + 10
}

pub fn calc_left(x : Int) -> Int {
  priv_adj(b::seed(x))
}
EOF
cat <<'EOF' > "$WS_D/right/pion.toml"
[package]
name = "right"
version = "0.1.0"

[dependencies]
b2 = { package = "base", path = "../base" }
EOF
cat <<'EOF' > "$WS_D/right/src/lib.pion"
import "b2"

pub fn calc_right(x : Int) -> Int {
  b2::seed(x) * 2 + 5
}
EOF
cat <<'EOF' > "$WS_D/app/pion.toml"
[package]
name = "app"
version = "0.1.0"

[dependencies]
l = { package = "left", path = "../left" }
r = { package = "right", path = "../right" }
EOF
cat <<'EOF' > "$WS_D/app/src/main.pion"
import "l"
import "r"

pub fn main(w : World) -> Int {
  let v = l::calc_left(10) + r::calc_right(10)
  io_println(w, "diamond=" + v.to_string())
  0
}
EOF

# 0. Check 1/1 linker determinism baseline on this host
CAS_B1="$TMP_DIR/cas_base1"
CAS_B2="$TMP_DIR/cas_base2"
mkdir -p "$CAS_B1" "$CAS_B2"
PION_CACHE_DIR="$CAS_B1" "$PIONC" build --jobs 1 -o "$TMP_DIR/bin_b1" "$WS_D/app"
PION_CACHE_DIR="$CAS_B2" "$PIONC" build --jobs 1 -o "$TMP_DIR/bin_b2" "$WS_D/app"
LINKER_DET=0
if [ "$(sha256_file "$TMP_DIR/bin_b1")" = "$(sha256_file "$TMP_DIR/bin_b2")" ]; then
  LINKER_DET=1
fi
echo "ws_parallel_build: host linker 1/1 determinism=$LINKER_DET"

# --- Contract A.1: Cold empty CAS build (Native + Wasm32) ---
CAS_A1_J1="$TMP_DIR/cas_a1_j1"
CAS_A1_J4="$TMP_DIR/cas_a1_j4"
mkdir -p "$CAS_A1_J1" "$CAS_A1_J4"
PION_CACHE_DIR="$CAS_A1_J1" "$PIONC" build --jobs 1 -o "$TMP_DIR/a1_j1" "$WS_D/app"
PION_CACHE_DIR="$CAS_A1_J4" "$PIONC" build --jobs 4 -o "$TMP_DIR/a1_j4" "$WS_D/app"
assert_cas_parity "A.1-native-cold" "$CAS_A1_J1" "$CAS_A1_J4"
if [ "$LINKER_DET" -eq 1 ]; then
  test "$(sha256_file "$TMP_DIR/a1_j1")" = "$(sha256_file "$TMP_DIR/a1_j4")"
fi
test "$("$TMP_DIR/a1_j1")" = "diamond=126"
test "$("$TMP_DIR/a1_j4")" = "diamond=126"

if command -v node >/dev/null 2>&1; then
  CAS_W1="$TMP_DIR/cas_w1"
  CAS_W4="$TMP_DIR/cas_w4"
  mkdir -p "$CAS_W1" "$CAS_W4"
  PION_CACHE_DIR="$CAS_W1" "$PIONC" build --jobs 1 --target wasm32 -o "$TMP_DIR/a1_j1.wasm" "$WS_D/app"
  PION_CACHE_DIR="$CAS_W4" "$PIONC" build --jobs 4 --target wasm32 -o "$TMP_DIR/a1_j4.wasm" "$WS_D/app"
  assert_cas_parity "A.1-wasm-cold" "$CAS_W1" "$CAS_W4"
  test "$(sha256_file "$TMP_DIR/a1_j1.wasm")" = "$(sha256_file "$TMP_DIR/a1_j4.wasm")"
  test "$(node "$WASM_RT" "$TMP_DIR/a1_j4.wasm")" = "diamond=126"
fi
echo "Contract A.1 (cold diamond Native + Wasm32): OK"

# --- Contract A.2: Full hot CAS rebuild ---
PION_CACHE_DIR="$CAS_A1_J1" "$PIONC" build --jobs 1 -o "$TMP_DIR/a2_j1" "$WS_D/app"
PION_CACHE_DIR="$CAS_A1_J4" "$PIONC" build --jobs 4 -o "$TMP_DIR/a2_j4" "$WS_D/app"
assert_cas_parity "A.2-native-hot" "$CAS_A1_J1" "$CAS_A1_J4"
test "$("$TMP_DIR/a2_j4")" = "diamond=126"
echo "Contract A.2 (full hot CAS): OK"

# --- Contract A.3: Single-package private edit semi-hot rebuild ---
cat <<'EOF' > "$WS_D/left/src/lib.pion"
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
cat <<'EOF' > "$WS_D/left/src/lib.pion"
import "b"

pub fn calc_left(x : Int, y : Int) -> Int {
  b::seed(x) + y
}
EOF
cat <<'EOF' > "$WS_D/app/src/main.pion"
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

# --- Contract A.5: Legitimate empty .pionstub (pub generic fn) + empty .pionsig ---
WS_E="$TMP_DIR/ws_empty_stub"
mkdir -p "$WS_E/g1/src" "$WS_E/g2/src" "$WS_E/nopub/src" "$WS_E/app/src"
cat <<'EOF' > "$WS_E/g1/pion.toml"
[package]
name = "g1"
version = "0.1.0"
EOF
cat <<'EOF' > "$WS_E/g1/src/lib.pion"
pub fn id1[T](x : T) -> T {
  x
}
EOF
cat <<'EOF' > "$WS_E/g2/pion.toml"
[package]
name = "g2"
version = "0.1.0"
EOF
cat <<'EOF' > "$WS_E/g2/src/lib.pion"
pub fn id2[T](x : T) -> T {
  x
}
EOF
cat <<'EOF' > "$WS_E/nopub/pion.toml"
[package]
name = "nopub"
version = "0.1.0"
EOF
cat <<'EOF' > "$WS_E/nopub/src/lib.pion"
fn internal_only() -> Int {
  42
}
EOF
cat <<'EOF' > "$WS_E/app/pion.toml"
[package]
name = "app_empty"
version = "0.1.0"

[dependencies]
g1 = { path = "../g1" }
g2 = { path = "../g2" }
nopub = { path = "../nopub" }
EOF
cat <<'EOF' > "$WS_E/app/src/main.pion"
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
PION_CACHE_DIR="$CAS_E1" "$PIONC" build --jobs 1 -o "$TMP_DIR/e_j1" "$WS_E/app"
PION_CACHE_DIR="$CAS_E4" "$PIONC" build --jobs 4 -o "$TMP_DIR/e_j4" "$WS_E/app"
assert_cas_parity "A.5-empty-stub-and-sig" "$CAS_E1" "$CAS_E4"
test "$("$TMP_DIR/e_j4")" = "empty=42"
# Confirm 0-byte .pionstub files (pub generic fns g1/g2 + private-only nopub) and all .pionsig files were legitimately published.
python3 - "$CAS_E4/sig" <<'PY'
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
cat <<'EOF' > "$WS_P96/safe_helper/pion.toml"
[package]
name = "safe_helper"
version = "0.1.0"
EOF
cat <<'EOF' > "$WS_P96/safe_helper/src/lib.pion"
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
cat <<'EOF' > "$WS_P96/keep_helper/pion.toml"
[package]
name = "keep_helper"
version = "0.1.0"
EOF
cat <<'EOF' > "$WS_P96/keep_helper/src/lib.pion"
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
cat <<'EOF' > "$WS_P96/bridge/pion.toml"
[package]
name = "bridge"
version = "0.1.0"

[dependencies]
x = { package = "keep_helper", path = "../keep_helper" }
EOF
cat <<'EOF' > "$WS_P96/bridge/src/lib.pion"
import "x"

pub fn forward(v : StrView) -> StrView {
  x::inspect(v)
}
EOF
cat <<'EOF' > "$WS_P96/app/pion.toml"
[package]
name = "app_p96"
version = "0.1.0"

[dependencies]
x = { package = "safe_helper", path = "../safe_helper" }
bridge = { path = "../bridge" }
EOF
cat <<'EOF' > "$WS_P96/app/src/main.pion"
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
cat <<'EOF' > "$WS_ERR/aa_first/pion.toml"
[package]
name = "aa_first"
version = "0.1.0"
EOF
# Make aa_first slightly larger so zz_second finishes faster in parallel,
# proving parent waits for aa_first and returns aa_first's diagnostic!
python3 - "$WS_ERR/aa_first/src/lib.pion" <<'PY'
import sys
lines = []
for i in range(400):
    lines.append(f"fn pad_{i}(x : Int) -> Int {{ x + {i} }}")
lines.append('pub fn first_bad() -> Int { "not_an_int_first" }')
with open(sys.argv[1], "w") as f:
    f.write("\n".join(lines) + "\n")
PY
cat <<'EOF' > "$WS_ERR/zz_second/pion.toml"
[package]
name = "zz_second"
version = "0.1.0"
EOF
cat <<'EOF' > "$WS_ERR/zz_second/src/lib.pion"
pub fn second_bad() -> Int {
  "not_an_int_second"
}
EOF
cat <<'EOF' > "$WS_ERR/app/pion.toml"
[package]
name = "app_err"
version = "0.1.0"

[dependencies]
aa_first = { path = "../aa_first" }
zz_second = { path = "../zz_second" }
EOF
cat <<'EOF' > "$WS_ERR/app/src/main.pion"
import "aa_first"
import "zz_second"

pub fn main(_w : World) -> Int {
  aa_first::first_bad() + zz_second::second_bad()
}
EOF
CAS_ERR1="$TMP_DIR/cas_err1"
CAS_ERR4="$TMP_DIR/cas_err4"
mkdir -p "$CAS_ERR1" "$CAS_ERR4"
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

# --- Contract A.10: Wasm32 PION_CACHE_MAX_KB=1 tight-budget regression (cold & partial-hit) ---
if command -v node >/dev/null 2>&1; then
  CAS_WM1="$TMP_DIR/cas_wmax1_j1"
  CAS_WM4="$TMP_DIR/cas_wmax1_j4"
  mkdir -p "$CAS_WM1" "$CAS_WM4"
  PION_CACHE_MAX_KB=1 PION_CACHE_DIR="$CAS_WM1" "$PIONC" build --jobs 1 --target wasm32 -o "$TMP_DIR/wm1_cold.wasm" "$WS_D/app"
  PION_CACHE_MAX_KB=1 PION_CACHE_DIR="$CAS_WM4" "$PIONC" build --jobs 4 --target wasm32 -o "$TMP_DIR/wm4_cold.wasm" "$WS_D/app"
  test "$(sha256_file "$TMP_DIR/wm1_cold.wasm")" = "$(sha256_file "$TMP_DIR/wm4_cold.wasm")"
  test "$(node "$WASM_RT" "$TMP_DIR/wm4_cold.wasm")" = "diamond=119"
  # Second build against the 1KB-evicted CAS (partial-hit / re-eviction path)
  PION_CACHE_MAX_KB=1 PION_CACHE_DIR="$CAS_WM1" "$PIONC" build --jobs 1 --target wasm32 -o "$TMP_DIR/wm1_re.wasm" "$WS_D/app"
  PION_CACHE_MAX_KB=1 PION_CACHE_DIR="$CAS_WM4" "$PIONC" build --jobs 4 --target wasm32 -o "$TMP_DIR/wm4_re.wasm" "$WS_D/app"
  test "$(sha256_file "$TMP_DIR/wm1_re.wasm")" = "$(sha256_file "$TMP_DIR/wm4_re.wasm")"
  test "$(node "$WASM_RT" "$TMP_DIR/wm4_re.wasm")" = "diamond=119"
  echo "Contract A.10 (Wasm32 PION_CACHE_MAX_KB=1 cold & partial-hit parity): OK"
fi

# --- Contract A.11: UTF-8 non-ASCII cache directory path parity ---
CAS_U1="$TMP_DIR/同一目录/cas_utf8_1"
CAS_U4="$TMP_DIR/同一目录/cas_utf8_4"
mkdir -p "$CAS_U1" "$CAS_U4"
PION_CACHE_DIR="$CAS_U1" "$PIONC" build --jobs 1 -o "$TMP_DIR/u_j1" "$WS_D/app"
PION_CACHE_DIR="$CAS_U4" "$PIONC" build --jobs 4 -o "$TMP_DIR/u_j4" "$WS_D/app"
assert_cas_parity "A.11-utf8-cache-dir" "$CAS_U1" "$CAS_U4"
test "$("$TMP_DIR/u_j1")" = "diamond=119"
test "$("$TMP_DIR/u_j4")" = "diamond=119"
echo "Contract A.11 (UTF-8 non-ASCII cache dir parity): OK"

# --- Contract A.12: SIGCHLD=SIG_IGN regression (graceful serial fallback, byte-identical Wasm32) ---
if command -v node >/dev/null 2>&1; then
  CAS_SIG1="$TMP_DIR/cas_sigchld_1"
  CAS_SIG4="$TMP_DIR/cas_sigchld_4"
  mkdir -p "$CAS_SIG1" "$CAS_SIG4"
  PION_CACHE_DIR="$CAS_SIG1" "$PIONC" build --jobs 1 --target wasm32 -o "$TMP_DIR/sig1.wasm" "$WS_D/app"
  python3 - "$PIONC" "$CAS_SIG4" "$TMP_DIR/sig4.wasm" "$WS_D/app" <<'PY'
import os, signal, subprocess, sys
pionc, cas_dir, out_wasm, app_dir = sys.argv[1:5]
signal.signal(signal.SIGCHLD, signal.SIG_IGN)
env = os.environ.copy()
env["PION_CACHE_DIR"] = cas_dir
p = subprocess.run([pionc, "build", "--jobs", "4", "--target", "wasm32", "-o", out_wasm, app_dir], env=env, capture_output=True, text=True)
assert p.returncode == 0, f"FAIL [A.12 SIGCHLD=SIG_IGN]: rc={p.returncode}\nSTDOUT:{p.stdout}\nSTDERR:{p.stderr}"
PY
  test "$(sha256_file "$TMP_DIR/sig1.wasm")" = "$(sha256_file "$TMP_DIR/sig4.wasm")"
  test "$(node "$WASM_RT" "$TMP_DIR/sig4.wasm")" = "diamond=119"
  echo "Contract A.12 (SIGCHLD=SIG_IGN graceful fallback parity): OK"
fi

# --- Contract B.1: Dual external processes racing on shared CAS (FIFO start gate, zero sleep) ---
CAS_RACE="$TMP_DIR/cas_race"
mkdir -p "$CAS_RACE"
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
cas_manifest "$CAS_RACE" >/dev/null
echo "Contract B.1 (dual external process shared CAS race incl. empty sig/stub): OK"

# --- Contract B.2: Parent SIGKILL pre-publish barrier (FIFO, zero sleep) ---
CAS_KILL="$TMP_DIR/cas_kill"
BDIR="$TMP_DIR/barrier"
mkdir -p "$CAS_KILL/ws_stage" "$BDIR"
mkfifo "$BDIR/ready.fifo" "$BDIR/release.fifo" "$BDIR/lock_ready.fifo" "$BDIR/lock_stop.fifo"
# Plant an active stage dir with a live flock on .lock, plus an unlocked stale stage dir
# sharing our live shell PID $$ (proving GC uses advisory .lock, not PID-namespace PID).
ACTIVE_STAGE="$CAS_KILL/ws_stage/.pion_ws.$$.999999"
UNLOCKED_SAME_PID_STAGE="$CAS_KILL/ws_stage/.pion_ws.$$.888888"
mkdir -p "$ACTIVE_STAGE" "$UNLOCKED_SAME_PID_STAGE"
printf 'active\n' > "$ACTIVE_STAGE/keep.txt"
: > "$UNLOCKED_SAME_PID_STAGE/.lock"
printf 'stale\n' > "$UNLOCKED_SAME_PID_STAGE/stale.txt"

python3 - "$ACTIVE_STAGE/.lock" "$BDIR/lock_ready.fifo" "$BDIR/lock_stop.fifo" <<'PY' &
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
python3 - "$BDIR/lock_ready.fifo" "$LOCK_HOLDER_PID" <<'PY'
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
python3 - "$BDIR/ready.fifo" "$PARENT_PID" "$CAS_KILL" <<'PY'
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
python3 - "$CAS_KILL" <<'PY'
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
python3 - "$CAS_KILL/ws_stage" "$PARENT_PID" "$$" <<'PY'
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
echo "Contract B.2 (parent SIGKILL barrier, zero partial CAS, .lock-based stale stage GC + active kept): OK"

# --- Contract B.3: .gc.lock fail-closed (both stage creation and GC fail closed when .gc.lock is a directory) ---
CAS_FC1="$TMP_DIR/cas_gc_fc1"
CAS_FC4="$TMP_DIR/cas_gc_fc4"
mkdir -p "$CAS_FC1" "$CAS_FC4/ws_stage/.gc.lock" "$CAS_FC4/ws_stage/.pion_ws.999999.0"
: > "$CAS_FC4/ws_stage/.pion_ws.999999.0/.lock"
printf 'preserve_me\n' > "$CAS_FC4/ws_stage/.pion_ws.999999.0/keep.txt"
PION_CACHE_DIR="$CAS_FC1" "$PIONC" build --jobs 1 -o "$TMP_DIR/fc_j1" "$WS_D/app"
PION_CACHE_DIR="$CAS_FC4" "$PIONC" build --jobs 4 -o "$TMP_DIR/fc_j4" "$WS_D/app"
assert_cas_parity "B.3-gc-lock-fail-closed" "$CAS_FC1" "$CAS_FC4"
test "$("$TMP_DIR/fc_j1")" = "diamond=119"
test "$("$TMP_DIR/fc_j4")" = "diamond=119"
test -f "$CAS_FC4/ws_stage/.pion_ws.999999.0/keep.txt"
echo "Contract B.3 (.gc.lock fail-closed on stage create & GC, serial fallback parity): OK"

# --- Default threshold check: tiny packages stay in-process (no ws_stage created) and stay byte-identical ---
CAS_DEF1="$TMP_DIR/cas_def1"
CAS_DEF4="$TMP_DIR/cas_def4"
mkdir -p "$CAS_DEF1" "$CAS_DEF4"
env -u PION_WS_PAR_MIN_PKG_BYTES PION_CACHE_DIR="$CAS_DEF1" "$PIONC" build --jobs 1 -o "$TMP_DIR/def_j1" "$WS_E/app"
env -u PION_WS_PAR_MIN_PKG_BYTES PION_CACHE_DIR="$CAS_DEF4" "$PIONC" build --jobs 4 -o "$TMP_DIR/def_j4" "$WS_E/app"
assert_cas_parity "default-threshold-small-pkgs" "$CAS_DEF1" "$CAS_DEF4"
test ! -d "$CAS_DEF4/ws_stage"
test "$("$TMP_DIR/def_j4")" = "empty=42"
echo "Default threshold small-pkg in-process fast-path: OK"

# --- Contract A.13: Cross-package cold vs hot `.pionstub` runtime parity (generic fns, escapes, ECall(EField), SForIn, SLetTuple, generic method & generic impl) ---
WS_STUB="$TMP_DIR/ws_stub_fidelity"
mkdir -p "$WS_STUB/up/src" "$WS_STUB/app/src"
cat <<'EOF' > "$WS_STUB/up/pion.toml"
[package]
name = "up"
version = "0.1.0"
EOF
cat <<'EOF' > "$WS_STUB/up/src/lib.pion"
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
cat <<'EOF' > "$WS_STUB/app/pion.toml"
[package]
name = "app_stub"
version = "0.1.0"

[dependencies]
up = { path = "../up" }
EOF
cat <<'EOF' > "$WS_STUB/app/src/main.pion"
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

# --- Contract C: Native CAS zero-byte ssa/ cleanup, Wasm32 ssa/ retention, concurrent temp-SSA safety & parallel c_sources ---
assert_ssa_empty() {
  _label="$1"
  _cdir="$2"
  if [ -d "$_cdir/ssa" ]; then
    _cnt=$(ls -A "$_cdir/ssa" | wc -l | tr -d ' ')
    if [ "$_cnt" != "0" ]; then
      echo "FAIL [$_label]: expected 0 files in $_cdir/ssa, found $_cnt:" >&2
      ls -la "$_cdir/ssa" >&2
      exit 1
    fi
  fi
}

# C.1: Native workspace cold build leaves 0 bytes in cas/ssa/ and hot rebuild hits 100% obj/
CAS_C1="$TMP_DIR/cas_c1_nat"
mkdir -p "$CAS_C1"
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
cat <<'EOF' > "$TMP_DIR/c2_single.pion"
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
cat <<'EOF' > "$TMP_DIR/c2_multi/a.pion"
pub fn helper_a(x : Int) -> Int { x + 40 }
EOF
cat <<'EOF' > "$TMP_DIR/c2_multi/b.pion"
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
PION_KEEP_NATIVE_SSA=1 PION_CACHE_DIR="$CAS_C3" "$PIONC" build --jobs 4 -o "$TMP_DIR/c3_bin" "$WS_D/app"
test "$(ls -1 "$CAS_C3/ssa/"*.ssa | wc -l | tr -d ' ')" -ge 4

# C.4: Wasm32 still writes and hits cas/ssa/
if command -v node >/dev/null 2>&1; then
  CAS_C4="$TMP_DIR/cas_c4_wasm"
  mkdir -p "$CAS_C4"
  PION_CACHE_DIR="$CAS_C4" "$PIONC" build --jobs 4 --target wasm32 -o "$TMP_DIR/c4_cold.wasm" "$WS_D/app"
  test "$(ls -1 "$CAS_C4/ssa/"*.ssa | wc -l | tr -d ' ')" -ge 4
  PION_TRACE_CAS=1 PION_CACHE_DIR="$CAS_C4" "$PIONC" build --jobs 4 --target wasm32 -o "$TMP_DIR/c4_hot.wasm" "$WS_D/app" 2>"$TMP_DIR/c4_hot.trace"
  grep -q '\[cas-wasm\] pkg=app HIT ' "$TMP_DIR/c4_hot.trace"
  test "$(node "$WASM_RT" "$TMP_DIR/c4_hot.wasm")" = "$("$TMP_DIR/c1_cold")"
fi

# C.5: Two concurrent cold Native builds on the same shared CAS never delete each other's temp .ssa
CAS_C5="$TMP_DIR/cas_c5_race"
mkdir -p "$CAS_C5"
PION_CACHE_DIR="$CAS_C5" "$PIONC" build --jobs 4 -o "$TMP_DIR/c5_p1" "$WS_D/app" &
PID_C5_1=$!
PION_CACHE_DIR="$CAS_C5" "$PIONC" build --jobs 4 -o "$TMP_DIR/c5_p2" "$WS_D/app" &
PID_C5_2=$!
wait "$PID_C5_1"
wait "$PID_C5_2"
assert_ssa_empty "C.5-concurrent-race" "$CAS_C5"
test "$("$TMP_DIR/c5_p1")" = "$("$TMP_DIR/c5_p2")"

# C.6: Parallel workspace c_sources compilation (--jobs 1 vs --jobs 4 across 3 packages)
WS_CS="$TMP_DIR/ws_cstub_par"
mkdir -p "$WS_CS/c1/src" "$WS_CS/c2/src" "$WS_CS/app/src"
cat <<'EOF' > "$WS_CS/c1/pion.toml"
[package]
name = "c1"
version = "0.1.0"
[link]
c_sources = ["c1.c"]
EOF
cat <<'EOF' > "$WS_CS/c1/c1.c"
#include <stdint.h>
int64_t c1_val(int64_t x) { return x * 3 + 1; }
EOF
cat <<'EOF' > "$WS_CS/c1/src/lib.pion"
extern "C" fn c1_val(x : Int) -> Int
pub fn get1(x : Int) -> Int { c1_val(x) }
EOF
cat <<'EOF' > "$WS_CS/c2/pion.toml"
[package]
name = "c2"
version = "0.1.0"
[link]
c_sources = ["c2.c"]
EOF
cat <<'EOF' > "$WS_CS/c2/c2.c"
#include <stdint.h>
int64_t c2_val(int64_t x) { return x * 5 + 2; }
EOF
cat <<'EOF' > "$WS_CS/c2/src/lib.pion"
extern "C" fn c2_val(x : Int) -> Int
pub fn get2(x : Int) -> Int { c2_val(x) }
EOF
cat <<'EOF' > "$WS_CS/app/pion.toml"
[package]
name = "app_cs"
version = "0.1.0"
[dependencies]
c1 = { path = "../c1" }
c2 = { path = "../c2" }
EOF
cat <<'EOF' > "$WS_CS/app/src/main.pion"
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
PION_CACHE_DIR="$CAS_C6_1" "$PIONC" build --jobs 1 -o "$TMP_DIR/c6_j1" "$WS_CS/app"
PION_CACHE_DIR="$CAS_C6_4" "$PIONC" build --jobs 4 -o "$TMP_DIR/c6_j4" "$WS_CS/app"
assert_ssa_empty "C.6-cstub-j1" "$CAS_C6_1"
assert_ssa_empty "C.6-cstub-j4" "$CAS_C6_4"
test "$("$TMP_DIR/c6_j1")" = "cs=45"
test "$("$TMP_DIR/c6_j4")" = "cs=45"

# C.7: Downstream package type error leaves cas/ssa/ empty (and no leaked temp SSA)
WS_ERR="$TMP_DIR/ws_err_ssa"
mkdir -p "$WS_ERR/ok_dep/src" "$WS_ERR/bad_app/src"
cat <<'EOF' > "$WS_ERR/ok_dep/pion.toml"
[package]
name = "ok_dep"
version = "0.1.0"
EOF
cat <<'EOF' > "$WS_ERR/ok_dep/src/lib.pion"
pub fn ok_val(x : Int) -> Int { x + 1 }
EOF
cat <<'EOF' > "$WS_ERR/bad_app/pion.toml"
[package]
name = "bad_app"
version = "0.1.0"
[dependencies]
ok_dep = { path = "../ok_dep" }
EOF
cat <<'EOF' > "$WS_ERR/bad_app/src/main.pion"
import "ok_dep"
pub fn main(w : World) -> Int {
  let _ : String = ok_dep::ok_val(1)
  0
}
EOF
CAS_C7="$TMP_DIR/cas_c7_err"
mkdir -p "$CAS_C7"
if PION_CACHE_DIR="$CAS_C7" "$PIONC" build --jobs 4 -o "$TMP_DIR/c7_bad" "$WS_ERR/bad_app" >/dev/null 2>&1; then
  echo "FAIL [C.7]: expected downstream type error to fail build" >&2
  exit 1
fi
assert_ssa_empty "C.7-type-err" "$CAS_C7"

# C.8: `pionc test` leaves cas/ssa/ empty
WS_T="$TMP_DIR/ws_test_ssa"
mkdir -p "$WS_T/tdep/src" "$WS_T/tapp/src"
cat <<'EOF' > "$WS_T/tdep/pion.toml"
[package]
name = "tdep"
version = "0.1.0"
EOF
cat <<'EOF' > "$WS_T/tdep/src/lib.pion"
pub fn dbl(x : Int) -> Int { x * 2 }
EOF
cat <<'EOF' > "$WS_T/tapp/pion.toml"
[package]
name = "tapp"
version = "0.1.0"
[dependencies]
tdep = { path = "../tdep" }
EOF
cat <<'EOF' > "$WS_T/tapp/src/lib.pion"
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
T_JSON="$(PION_CACHE_DIR="$CAS_C8" "$PIONC" test --json --jobs 4 "$WS_T/tapp")"
printf '%s' "$T_JSON" | grep -q '"ok":true'
printf '%s' "$T_JSON" | grep -q '"failed":0'
assert_ssa_empty "C.8-pionc-test" "$CAS_C8"

# C.9: Large workspace (>64 KB ancestor + >64 KB siblings) --jobs 1 vs --jobs 4 byte-for-byte parity
# plus orphan ssa_tmp/.pion_ws.* crash-reaping check
WS_BIG="$TMP_DIR/ws_big_anc"
mkdir -p "$WS_BIG/anc/src" "$WS_BIG/s1/src" "$WS_BIG/s2/src" "$WS_BIG/app/src"
python3 - "$WS_BIG" <<'PYBIG'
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
: > "$CAS_C9_4/ssa_tmp/.pion_ws.999999.1/.lock"
printf 'stale orphan ssa\n' > "$CAS_C9_4/ssa_tmp/.pion_ws.999999.1/orphan.ssa"
PION_CACHE_DIR="$CAS_C9_1" "$PIONC" build --jobs 1 -o "$TMP_DIR/c9_j1" "$WS_BIG/app"
PION_CACHE_DIR="$CAS_C9_4" "$PIONC" build --jobs 4 -o "$TMP_DIR/c9_j4" "$WS_BIG/app"
assert_ssa_empty "C.9-big-j1" "$CAS_C9_1"
assert_ssa_empty "C.9-big-j4" "$CAS_C9_4"
assert_cas_parity "C.9-big-anc-parity" "$CAS_C9_1" "$CAS_C9_4"
test ! -d "$CAS_C9_4/ssa_tmp/.pion_ws.999999.1"
test "$("$TMP_DIR/c9_j1")" = "$("$TMP_DIR/c9_j4")"

# C.10: `pionc test` parallel DAG + 0-test package skip (--jobs 1 vs --jobs 4 CAS & test parity,
# comment/string/interp/raw-string false-positive immunity, inline test + _test.pion + raw test name,
# and unskipped leaf package error detection)
WS_TP="$TMP_DIR/ws_test_par"
mkdir -p "$WS_TP/tbase/src" "$WS_TP/tleft/src" "$WS_TP/tright/src" "$WS_TP/tapp/src"
cat <<'EOF' > "$WS_TP/tbase/pion.toml"
[package]
name = "tbase"
version = "0.1.0"
EOF
cat <<'EOF' > "$WS_TP/tbase/src/lib.pion"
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
cat <<'EOF' > "$WS_TP/tleft/pion.toml"
[package]
name = "tleft"
version = "0.1.0"
[dependencies]
tbase = { path = "../tbase" }
EOF
cat <<'EOF' > "$WS_TP/tleft/src/lib.pion"
import "tbase"
pub fn left_val() -> Int { tbase::base_val() + 1 }
test "left_inline_ok" {
  if left_val() != 22 { panic() }
}
EOF
cat <<'EOF' > "$WS_TP/tright/pion.toml"
[package]
name = "tright"
version = "0.1.0"
[dependencies]
tbase = { path = "../tbase" }
EOF
cat <<'EOF' > "$WS_TP/tright/src/lib.pion"
import "tbase"
pub fn right_val() -> Int { tbase::base_val() + 2 }
EOF
cat <<'EOF' > "$WS_TP/tright/src/right_test.pion"
test "right_file_ok" {
  if right_val() != 23 { panic() }
}
EOF
cat <<'EOF' > "$WS_TP/tapp/pion.toml"
[package]
name = "tapp_par"
version = "0.1.0"
[dependencies]
tleft = { path = "../tleft" }
tright = { path = "../tright" }
EOF
cat <<'EOF' > "$WS_TP/tapp/src/lib.pion"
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
cat <<'EOF' > "$WS_TERR/leaf/pion.toml"
[package]
name = "leaf_err"
version = "0.1.0"
EOF
cat <<'EOF' > "$WS_TERR/leaf/src/lib.pion"
pub fn bad() -> Int { "not_int" }
EOF
CAS_C10_ERR="$TMP_DIR/cas_c10_err"
mkdir -p "$CAS_C10_ERR"
if PION_CACHE_DIR="$CAS_C10_ERR" "$PIONC" test --release --json --jobs 4 "$WS_TERR/leaf" >/dev/null 2>&1; then
  echo "FAIL [C.10]: expected 0-test leaf package type error to fail pionc test" >&2
  exit 1
fi

# C.10b: Minimal private stub diagnostic parity across check, cold/hot build, and test --jobs 1/4
WS_PRIV="$TMP_DIR/ws_priv_diag"
mkdir -p "$WS_PRIV/pdep/src" "$WS_PRIV/pwarm/src" "$WS_PRIV/papp/src"
cat <<'EOF' > "$WS_PRIV/pdep/pion.toml"
[package]
name = "pdep"
version = "0.1.0"
EOF
cat <<'EOF' > "$WS_PRIV/pdep/src/lib.pion"
pub struct Box { v : Int }
fn helper(xs : Array[Int], k : Int) -> Int { xs.length() + k }
fn Box::secret(self : Box, k : Int) -> Int { self.v + k }
let TABLE : Array[Int] = [1, 2, 3]
pub fn p1() -> Int { 1 }
pub fn p2() -> Int { 2 }
pub fn p3() -> Int { 3 }
pub fn p4() -> Int { 4 }
EOF
cat <<'EOF' > "$WS_PRIV/pwarm/pion.toml"
[package]
name = "pwarm"
version = "0.1.0"
[dependencies]
pdep = { path = "../pdep" }
EOF
cat <<'EOF' > "$WS_PRIV/pwarm/src/main.pion"
import "pdep"
pub fn main() -> Int { pdep::p1() }
EOF
cat <<'EOF' > "$WS_PRIV/papp/pion.toml"
[package]
name = "papp"
version = "0.1.0"
[dependencies]
pdep = { path = "../pdep" }
EOF
cat <<'EOF' > "$WS_PRIV/papp/src/main.pion"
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
# Warm pdep into CAS_PRIV_HOT first so papp build hits pdep's .pionstub
PION_CACHE_DIR="$CAS_PRIV_HOT" "$PIONC" build --release -o "$TMP_DIR/pwarm_bin" "$WS_PRIV/pwarm" >/dev/null
test "$(ls "$CAS_PRIV_HOT"/sig/*.pionstub 2>/dev/null | wc -l)" -ge 1
D_CHK="$(PION_CACHE_DIR="$CAS_PRIV_COLD" "$PIONC" check --json "$WS_PRIV/papp" 2>&1 || true)"
D_BLD_COLD="$(PION_CACHE_DIR="$TMP_DIR/cas_priv_bcold" "$PIONC" build --release --jobs 1 -o "$TMP_DIR/papp_bc" "$WS_PRIV/papp" 2>&1 || true)"
D_BLD_HOT="$(PION_CACHE_DIR="$CAS_PRIV_HOT" PION_WS_PAR_MIN_PKG_BYTES=0 "$PIONC" build --release --jobs 4 -o "$TMP_DIR/papp_bh" "$WS_PRIV/papp" 2>&1 || true)"
D_TST_1="$(PION_CACHE_DIR="$CAS_PRIV_T1" "$PIONC" test --release --jobs 1 --json "$WS_PRIV/papp" 2>&1 || true)"
D_TST_4="$(PION_CACHE_DIR="$CAS_PRIV_T4" PION_WS_PAR_MIN_PKG_BYTES=0 "$PIONC" test --release --jobs 4 --json "$WS_PRIV/papp" 2>&1 || true)"
python3 - "$D_CHK" "$D_BLD_COLD" "$D_BLD_HOT" "$D_TST_1" "$D_TST_4" <<'PY'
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
cat <<'EOF' > "$WS_TP/tbin/pion.toml"
[package]
name = "tbin_par"
version = "0.1.0"
[dependencies]
tleft = { path = "../tleft" }
tright = { path = "../tright" }
EOF
cat <<'EOF' > "$WS_TP/tbin/src/main.pion"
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

echo "Contract C (Native zero-byte ssa/ cleanup, PION_KEEP_NATIVE_SSA=1, Wasm32 ssa/ retention, concurrent temp-SSA race, parallel c_sources, err/test/big-anc/test-dag/priv-diag/stub-fallback parity + orphan reap): OK"

# --- Contract D: Overlapped background QBE workers (CAS parity + error cleanup + SIGCHLD fallback) ---
CAS_QOV1="$TMP_DIR/cas_qov_1"
CAS_QOV4="$TMP_DIR/cas_qov_4"
mkdir -p "$CAS_QOV1" "$CAS_QOV4"
PION_CACHE_DIR="$CAS_QOV1" "$PIONC" build --release --jobs 1 -o "$TMP_DIR/qov_j1" "$WS_D/app"
PION_CACHE_DIR="$CAS_QOV4" PION_WS_QBE_OVERLAP_MIN_BYTES=1 "$PIONC" build --release --jobs 4 -o "$TMP_DIR/qov_j4" "$WS_D/app"
assert_cas_parity "D.1-qbe-overlap-build" "$CAS_QOV1" "$CAS_QOV4"
test "$("$TMP_DIR/qov_j4")" = "diamond=119"

CAS_QOV_T1="$TMP_DIR/cas_qov_t1"
CAS_QOV_T4="$TMP_DIR/cas_qov_t4"
mkdir -p "$CAS_QOV_T1" "$CAS_QOV_T4"
T_QOV1="$(PION_CACHE_DIR="$CAS_QOV_T1" "$PIONC" test --deps --release --json --jobs 1 "$WS_TP/tapp")"
T_QOV4="$(PION_CACHE_DIR="$CAS_QOV_T4" PION_WS_QBE_OVERLAP_MIN_BYTES=1 "$PIONC" test --deps --release --json --jobs 4 "$WS_TP/tapp")"
printf '%s' "$T_QOV1" | grep -q '"ok":true'
printf '%s' "$T_QOV4" | grep -q '"ok":true'
assert_cas_parity "D.2-qbe-overlap-test" "$CAS_QOV_T1" "$CAS_QOV_T4"

# Downstream compile error with overlapped QBE enabled must publish zero `.o` files
CAS_QOV_ERR="$TMP_DIR/cas_qov_err"
mkdir -p "$CAS_QOV_ERR"
if PION_CACHE_DIR="$CAS_QOV_ERR" PION_WS_QBE_OVERLAP_MIN_BYTES=1 "$PIONC" build --release --jobs 4 -o "$TMP_DIR/qov_err" "$WS_ERR/app" >/dev/null 2>&1; then
  echo "ERROR: Contract D.3 expected compile error" >&2
  exit 1
fi
test "$(find "$CAS_QOV_ERR/obj" -maxdepth 1 -type f 2>/dev/null | wc -l | tr -d ' ')" = "0"

# Contract D.4: Overlapped QBE slot-reservation & fail-open progress stress regression.
# Exercises a mixed worker-worthy (>52 KB, >256 KiB SSA) + in-process fallback
# (<52 KB) DAG across repeated cold-CAS runs to catch the livelock where
# `maybe_spawn_qbe_workers` reaps the last pkg worker (`pkg_in_flight == 0`),
# fills all `max_workers` slots with QBE batches, and a fallback package hits `continue`.
WS_QOV_LL="$TMP_DIR/ws_qov_livelock"
python3 - "$WS_QOV_LL" <<'PY'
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
env -u LIBRARY_PATH PION_CACHE_DIR="$CAS_QOV_LL1" PION_WS_PAR_MIN_PKG_BYTES=52000 "$PIONC" build --release --jobs 1 -o "$TMP_DIR/qov_ll_j1" "$WS_QOV_LL/app"
QOV_LL_REF="$("$TMP_DIR/qov_ll_j1")"

python3 - "$PIONC" "$WS_QOV_LL/app" "$TMP_DIR" "$QOV_LL_REF" <<'PY'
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
  CAS_MAC_N1="$TMP_DIR/cas_mac_nodir_nolib"
  CAS_MAC_N2="$TMP_DIR/cas_mac_nodir_lib"
  mkdir -p "$CAS_MAC_N1" "$CAS_MAC_N2"
  env -u LIBRARY_PATH MACOSX_DEPLOYMENT_TARGET=13.0 PION_NO_DIRECT_OBJ=1 PION_CACHE_DIR="$CAS_MAC_N1" \
    "$PIONC" build --release --jobs 1 -o "$TMP_DIR/mac_nodir_1" "$WS_QOV_LL/app"
  env LIBRARY_PATH=/usr/local/lib MACOSX_DEPLOYMENT_TARGET=13.0 PION_NO_DIRECT_OBJ=1 PION_CACHE_DIR="$CAS_MAC_N2" \
    "$PIONC" build --release --jobs 2 -o "$TMP_DIR/mac_nodir_2" "$WS_QOV_LL/app"
  assert_cas_parity "D.4-macos-nodir-deploy-target-libpath" "$CAS_MAC_N1" "$CAS_MAC_N2"

  # R2 P1: `--emit-obj` (direct QBE) vs `--emit-asm --emit-obj` (assembler) must use distinct CAS keys
  # and cross hot-hit into the assembler CAS must still emit the direct QBE object byte-for-byte.
  MAC_SF="$TMP_DIR/mac_obj_mode.pion"
  cat > "$MAC_SF" <<'EOF'
pub fn main() -> Int { 42 }
EOF
  CAS_MAC_OBJ_DIR="$TMP_DIR/cas_mac_obj_dir"
  CAS_MAC_OBJ_ASM="$TMP_DIR/cas_mac_obj_asm"
  mkdir -p "$CAS_MAC_OBJ_DIR" "$CAS_MAC_OBJ_ASM"
  env -u PION_NO_DIRECT_OBJ MACOSX_DEPLOYMENT_TARGET=13.0 PION_CACHE_DIR="$CAS_MAC_OBJ_DIR" \
    "$PIONC" build --release --emit-obj "$TMP_DIR/mac_dir.o" "$MAC_SF"
  env -u PION_NO_DIRECT_OBJ MACOSX_DEPLOYMENT_TARGET=13.0 PION_CACHE_DIR="$CAS_MAC_OBJ_ASM" \
    "$PIONC" build --release --emit-asm "$TMP_DIR/mac_asm.s" --emit-obj "$TMP_DIR/mac_asm.o" "$MAC_SF"
  env -u PION_NO_DIRECT_OBJ MACOSX_DEPLOYMENT_TARGET=13.0 PION_CACHE_DIR="$CAS_MAC_OBJ_ASM" \
    "$PIONC" build --release --emit-obj "$TMP_DIR/mac_cross.o" "$MAC_SF"
  python3 - "$CAS_MAC_OBJ_DIR" "$CAS_MAC_OBJ_ASM" "$TMP_DIR/mac_dir.o" "$TMP_DIR/mac_cross.o" <<'PY'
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
  python3 - "$CAS_MAC_PATCH_CC" <<'PY'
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
  env -u MACOSX_DEPLOYMENT_TARGET -u CC -u LIBRARY_PATH PION_CACHE_DIR="$CAS_MAC_DEF" \
    "$PIONC" build --release -o "$TMP_DIR/mac_default_bin" "$MAC_SF"
  if ! otool -l "$TMP_DIR/mac_default_bin" | grep -Eq "minos ${HOST_MIN_VER}($|[[:space:]])"; then
    echo "FAIL [D.4-macos-default-major-minor]: expected minos ${HOST_MIN_VER} in $TMP_DIR/mac_default_bin" >&2
    otool -l "$TMP_DIR/mac_default_bin" | grep -A 4 LC_BUILD_VERSION >&2 || true
    exit 1
  fi
  # Use a CC wrapper that clears MACOSX_DEPLOYMENT_TARGET in the child compiler
  # so this check genuinely catches omitting `-mmacosx-version-min` in build-runtime.sh.
  CC_NO_ENV="$TMP_DIR/cc_no_deploy_env.sh"
  cat > "$CC_NO_ENV" <<'EOF'
#!/bin/sh
unset MACOSX_DEPLOYMENT_TARGET
exec /usr/bin/clang "$@"
EOF
  chmod +x "$CC_NO_ENV"
  RT_MAC14="$TMP_DIR/libpionrt_mac14.a"
  CC="$CC_NO_ENV" MACOSX_DEPLOYMENT_TARGET=14.0 sh "$ROOT_DIR/scripts/build-runtime.sh" --rt-lib "$RT_MAC14" >/dev/null
  if ! otool -l "$RT_MAC14" | grep -Eq "minos 14\.0($|[[:space:]])"; then
    echo "FAIL [D.4-macos-rt-deploy-target]: expected minos 14.0 in $RT_MAC14" >&2
    otool -l "$RT_MAC14" | grep -A 4 LC_BUILD_VERSION >&2 || true
    exit 1
  fi
  # Padded / multiline MACOSX_DEPLOYMENT_TARGET must produce byte-identical archive
  # to clean value (proving whole-string normalization and normalized flag probes).
  # Use real /usr/bin/clang (without clearing MACOSX_DEPLOYMENT_TARGET) so this
  # catches any unnormalized env leak into compiler flag probes as well.
  RT_MAC1351_A="$TMP_DIR/libpionrt_mac1351_a.a"
  RT_MAC1351_B="$TMP_DIR/libpionrt_mac1351_b.a"
  CC=/usr/bin/clang MACOSX_DEPLOYMENT_TARGET="13.5.1" sh "$ROOT_DIR/scripts/build-runtime.sh" --rt-lib "$RT_MAC1351_A" >/dev/null
  CC=/usr/bin/clang MACOSX_DEPLOYMENT_TARGET="$(printf '\n 13.5.1 \n14.0')" sh "$ROOT_DIR/scripts/build-runtime.sh" --rt-lib "$RT_MAC1351_B" >/dev/null
  if ! cmp -s "$RT_MAC1351_A" "$RT_MAC1351_B"; then
    echo "FAIL [D.4-macos-rt-ws-parity]: padded/multiline MACOSX_DEPLOYMENT_TARGET diverged from clean 13.5.1" >&2
    ls -l "$RT_MAC1351_A" "$RT_MAC1351_B" >&2
    exit 1
  fi
  CAS_MAC14_RT="$TMP_DIR/cas_mac14_rt"
  mkdir -p "$CAS_MAC14_RT"
  MAC14_WARN_LOG="$TMP_DIR/mac14_link.log"
  env -u CC -u LIBRARY_PATH MACOSX_DEPLOYMENT_TARGET=14.0 PION_RT_LIB="$RT_MAC14" PION_CACHE_DIR="$CAS_MAC14_RT" \
    "$PIONC" build --release -o "$TMP_DIR/mac14_rt_bin" "$MAC_SF" >"$MAC14_WARN_LOG" 2>&1
  if grep -q "built for newer" "$MAC14_WARN_LOG"; then
    echo "FAIL [D.4-macos-rt-no-ld-warn]: unexpected ld macOS version mismatch warning" >&2
    cat "$MAC14_WARN_LOG" >&2
    exit 1
  fi
fi

# Contract D.5: Cold-CAS vs Warm-CAS byte-identical determinism after a dependency-graph edit.
# Building `base` (app -> ulib, extra) warms `ulib` (.pionstub hit) before building `head`
# (app -> ulib only); `head` built on the warm CAS must be byte-identical to `head` built on
# a clean cold CAS (both native and wasm32).
HERM_WS="$TMP_DIR/ws_hermetic_cas"
mkdir -p "$HERM_WS/ulib/src" "$HERM_WS/extra/src" "$HERM_WS/app/src"
cat > "$HERM_WS/pion.toml" <<'EOF'
[workspace]
members = ["ulib", "extra", "app"]
EOF
cat > "$HERM_WS/ulib/pion.toml" <<'EOF'
[package]
name = "ulib"
version = "0.1.0"
EOF
cat > "$HERM_WS/ulib/src/lib.pion" <<'EOF'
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
#verify
pub fn verify_cdiv[T](t : T, d : Int) -> Int {
  let mut n = 55



  n /= d
  for let mut k = 10; k > 0; k /= d {
    n = n + k
  }
  n
}
EOF
cat > "$HERM_WS/extra/pion.toml" <<'EOF'
[package]
name = "extra"
version = "0.1.0"
EOF
cat > "$HERM_WS/extra/src/lib.pion" <<'EOF'
pub fn unused_dep() -> Int { 7 }
EOF
cat > "$HERM_WS/app/src/main.pion" <<'EOF'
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
  if args.length() > 1 && args[1] == "cdiv" {
    let _ = ulib::verify_cdiv(total, 0)
  }
  let res = ulib::generic_check(Some(total), items, 2)
  let oi = ulib::one_line_int(res)
  let od = ulib::one_line_dbl(res)
  let cv = ulib::verify_cdiv(res, 2)
  io_println(world, (res + oi + (od as Int) + cv).to_string())
  0
}
EOF
cat > "$HERM_WS/app/pion.toml" <<'EOF'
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
PION_CACHE_DIR="$CAS_HERM_COLD" PION_NO_WASM_OPT=1 \
  "$PIONC" build --release --jobs 2 --target wasm32 "$HERM_WS/app" -o "$TMP_DIR/d5_cold/app.wasm" >/dev/null
PION_CACHE_DIR="$CAS_HERM_COLD" \
  "$PIONC" build --release --jobs 2 "$HERM_WS/app" -o "$TMP_DIR/d5_cold/app" >/dev/null
(cd "$HERM_WS/ulib" && env -u PION_RT_LIB PION_CACHE_DIR="$CAS_PROF_COLD" \
  "$PIONC" build --profile=alloc --jobs 2 "$HERM_WS/app" -o "$TMP_DIR/d5_cold/prof_app" >/dev/null)

# Now warm CAS with `base` (extra present in [dependencies]), then switch back to `head`
cat > "$HERM_WS/app/pion.toml" <<'EOF'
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

cat > "$HERM_WS/app/pion.toml" <<'EOF'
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
# Verify cross-package generic panic & `#verify` compound-assign preserve exact sanitized file:line (`SPEC.md:46`) on BOTH cold & warm
WANT_PANIC_LINE=$(grep -n 'panic("missing")' "$HERM_WS/ulib/src/lib.pion" | head -n 1 | cut -d: -f1)
WANT_CDIV_LINE=$(grep -n 'n /= d' "$HERM_WS/ulib/src/lib.pion" | head -n 1 | cut -d: -f1)
WANT_DECL_LINE=$(grep -n 'pub fn generic_check' "$HERM_WS/ulib/src/lib.pion" | head -n 1 | cut -d: -f1)
set +e
D5_COLD_PANIC=$("$TMP_DIR/d5_cold/app" panic 2>&1)
D5_WARM_PANIC=$("$TMP_DIR/d5_warm/app" panic 2>&1)
D5_COLD_CDIV=$("$TMP_DIR/d5_cold/app" cdiv 2>&1)
D5_WARM_CDIV=$("$TMP_DIR/d5_warm/app" cdiv 2>&1)
set -e
if [ "$D5_COLD_PANIC" != "$D5_WARM_PANIC" ] || ! printf '%s' "$D5_WARM_PANIC" | grep -q "ulib/src/lib.pion:${WANT_PANIC_LINE}:"; then
  echo "FAIL [D.5-xpkg-panic-loc]: expected ulib/src/lib.pion:${WANT_PANIC_LINE}: cold='$D5_COLD_PANIC' warm='$D5_WARM_PANIC'" >&2
  exit 1
fi
if [ "$D5_COLD_CDIV" != "$D5_WARM_CDIV" ] || ! printf '%s' "$D5_WARM_CDIV" | grep -q "ulib/src/lib.pion:${WANT_CDIV_LINE}:"; then
  echo "FAIL [D.5-xpkg-cdiv-loc]: expected ulib/src/lib.pion:${WANT_CDIV_LINE}: cold='$D5_COLD_CDIV' warm='$D5_WARM_CDIV'" >&2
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
cat > "$RENAME_WS/pion.toml" <<'EOF'
[workspace]
members = ["tiny", "app"]
EOF
cat > "$RENAME_WS/tiny/pion.toml" <<'EOF'
[package]
name = "tiny"
version = "0.1.0"
EOF
cat > "$RENAME_WS/tiny/src/old.pion" <<'EOF'
pub fn get[T](opt : Option[T]) -> T { match opt { Some(v) => v, None => panic("missing") } }
EOF
cat > "$RENAME_WS/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
tiny = { path = "../tiny" }
EOF
cat > "$RENAME_WS/app/src/main.pion" <<'EOF'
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

# Contract D.6: Sound cross-package encapsulation early-cutoff (positive + adversarial negative + or-pattern cold==warm parity)
ENCAP_WS="$TMP_DIR/ws_encap_d6"
mkdir -p "$ENCAP_WS/core/src" "$ENCAP_WS/core2/src" "$ENCAP_WS/mid/src" "$ENCAP_WS/app/src"
cat > "$ENCAP_WS/pion.toml" <<'EOF'
[workspace]
members = ["core", "core2", "mid", "app"]
EOF
cat > "$ENCAP_WS/core/pion.toml" <<'EOF'
[package]
name = "core"
version = "0.1.0"
EOF
cat > "$ENCAP_WS/core/src/lib.pion" <<'EOF'
pub struct Boxed { pub v : Int }
pub fn f1(x : Int) -> Int { x + 1 }
pub fn f2(x : Int) -> Int { x + 2 }
pub fn f3(x : Int) -> Int { x + 3 }
pub fn f4(x : Int) -> Int { x + 4 }
pub fn compute(x : Int) -> Int { f1(x) + f2(x) }
EOF
cat > "$ENCAP_WS/core2/pion.toml" <<'EOF'
[package]
name = "core2"
version = "0.1.0"
EOF
cat > "$ENCAP_WS/core2/src/lib.pion" <<'EOF'
pub let BONUS : Int = { let a = [40, 2]; a[0] + a[1] }
pub fn compute(x : Int) -> Int { x + BONUS }
EOF
cat > "$ENCAP_WS/mid/pion.toml" <<'EOF'
[package]
name = "mid"
version = "0.1.0"

[dependencies]
core = { path = "../core" }
EOF
cat > "$ENCAP_WS/mid/src/lib.pion" <<'EOF'
import "core" as c
pub enum Mode { A, B, C }
pub fn m1(x : Int) -> Int { c::compute(x) }
pub fn m2(x : Int) -> Int { x * 2 }
pub fn m3(x : Int) -> Int { x * 3 }
pub fn m4(x : Int) -> Int { x * 4 }
pub fn pick_or[T](m : Mode, _v : T) -> Int {
  match m {
    Mode::A | Mode::B => 7
    Mode::C => 9
  }
}
EOF
cat > "$ENCAP_WS/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
mid = { path = "../mid" }
EOF
cat > "$ENCAP_WS/app/src/main.pion" <<'EOF'
import "mid" as m
pub fn main(world : World) -> Int {
  let v = m::m1(10) + m::pick_or(m::Mode::B, 1)
  io_println(world, v.to_string())
  0
}
test "encap_app_smoke" {
  if m::m1(10) + m::pick_or(m::Mode::B, 1) != 30 {
    panic("encap_app_smoke mismatch")
  }
}
EOF

CAS_D6_WARM="$TMP_DIR/cas_d6_warm"
CAS_D6_COLD="$TMP_DIR/cas_d6_cold"
mkdir -p "$CAS_D6_WARM" "$CAS_D6_COLD" "$TMP_DIR/d6_warm" "$TMP_DIR/d6_cold"
# 6a. Positive encapsulation early-cutoff (Native + check + Wasm32) + cold==warm 0-byte parity (same basename for Mach-O codesign)
PION_CACHE_DIR="$CAS_D6_WARM" "$PIONC" build --release --jobs 2 "$ENCAP_WS/app" -o "$TMP_DIR/d6_warm/app0" >/dev/null
PION_CACHE_DIR="$CAS_D6_WARM" "$PIONC" check --jobs 2 "$ENCAP_WS/app" >/dev/null
PION_CACHE_DIR="$CAS_D6_WARM" "$PIONC" test --jobs 2 "$ENCAP_WS/app" >/dev/null
PION_CACHE_DIR="$CAS_D6_WARM" "$PIONC" lint --json "$ENCAP_WS/app" >/dev/null
PION_CACHE_DIR="$CAS_D6_WARM" "$PIONC" query defs --json "$ENCAP_WS/app" >/dev/null
PION_CACHE_DIR="$CAS_D6_WARM" PION_NO_WASM_OPT=1 "$PIONC" build --release --jobs 2 --target wasm32 "$ENCAP_WS/app" -o "$TMP_DIR/d6_warm/app0.wasm" >/dev/null
printf '\npub fn added_pub_sig(x : Int, y : Int) -> Int { x + y }\n' >> "$ENCAP_WS/core/src/lib.pion"
D6_NAT_TRACE=$(PION_CACHE_DIR="$CAS_D6_WARM" PION_CAS_TRACE=1 "$PIONC" build --release --jobs 2 "$ENCAP_WS/app" -o "$TMP_DIR/d6_warm/app" 2>&1)
if ! printf '%s\n' "$D6_NAT_TRACE" | grep -q 'pkg=core MISS' || ! printf '%s\n' "$D6_NAT_TRACE" | grep -q 'pkg=mid MISS' || ! printf '%s\n' "$D6_NAT_TRACE" | grep -q 'pkg=app HIT'; then
  echo "FAIL [D.6-pos-native]: expected core=MISS mid=MISS app=HIT, got:\n$D6_NAT_TRACE" >&2
  exit 1
fi
PION_CACHE_DIR="$CAS_D6_COLD" "$PIONC" build --release --jobs 2 "$ENCAP_WS/app" -o "$TMP_DIR/d6_cold/app" >/dev/null
if ! cmp -s "$TMP_DIR/d6_warm/app" "$TMP_DIR/d6_cold/app" || [ "$("$TMP_DIR/d6_warm/app")" != "30" ]; then
  echo "FAIL [D.6-pos-native-parity]: warm early-cutoff != cold or bad output" >&2
  exit 1
fi
D6_CHK_TRACE=$(PION_CACHE_DIR="$CAS_D6_WARM" PION_CAS_TRACE=1 "$PIONC" check --jobs 2 "$ENCAP_WS/app" 2>&1)
if ! printf '%s\n' "$D6_CHK_TRACE" | grep -q 'pkg=core MISS' || ! printf '%s\n' "$D6_CHK_TRACE" | grep -q 'pkg=mid MISS' || ! printf '%s\n' "$D6_CHK_TRACE" | grep -q 'pkg=app HIT'; then
  echo "FAIL [D.6-pos-check]: expected core=MISS mid=MISS app=HIT, got:\n$D6_CHK_TRACE" >&2
  exit 1
fi
# 6a-extra. test / lint / query cold==warm parity after upstream encapsulated sig edit
PION_CACHE_DIR="$CAS_D6_WARM" "$PIONC" test --jobs 2 "$ENCAP_WS/app" >/dev/null
PION_CACHE_DIR="$CAS_D6_COLD" "$PIONC" test --jobs 2 "$ENCAP_WS/app" >/dev/null
D6_LINT_WARM=$(PION_CACHE_DIR="$CAS_D6_WARM" "$PIONC" lint --json "$ENCAP_WS/app")
D6_LINT_COLD=$(PION_CACHE_DIR="$CAS_D6_COLD" "$PIONC" lint --json "$ENCAP_WS/app")
if [ "$D6_LINT_WARM" != "$D6_LINT_COLD" ]; then
  echo "FAIL [D.6-pos-lint-parity]: warm lint != cold lint" >&2
  exit 1
fi
D6_QRY_WARM=$(PION_CACHE_DIR="$CAS_D6_WARM" "$PIONC" query defs --json "$ENCAP_WS/app")
D6_QRY_COLD=$(PION_CACHE_DIR="$CAS_D6_COLD" "$PIONC" query defs --json "$ENCAP_WS/app")
if [ "$D6_QRY_WARM" != "$D6_QRY_COLD" ]; then
  echo "FAIL [D.6-pos-query-parity]: warm query != cold query" >&2
  exit 1
fi
D6_WASM_TRACE=$(PION_CACHE_DIR="$CAS_D6_WARM" PION_NO_WASM_OPT=1 PION_CAS_TRACE=1 "$PIONC" build --release --jobs 2 --target wasm32 "$ENCAP_WS/app" -o "$TMP_DIR/d6_warm/app.wasm" 2>&1)
if ! printf '%s\n' "$D6_WASM_TRACE" | grep -q 'pkg=app HIT'; then
  echo "FAIL [D.6-pos-wasm]: expected app=HIT on Wasm32, got:\n$D6_WASM_TRACE" >&2
  exit 1
fi
PION_CACHE_DIR="$CAS_D6_COLD" PION_NO_WASM_OPT=1 "$PIONC" build --release --jobs 2 --target wasm32 "$ENCAP_WS/app" -o "$TMP_DIR/d6_cold/app.wasm" >/dev/null
if ! cmp -s "$TMP_DIR/d6_warm/app.wasm" "$TMP_DIR/d6_cold/app.wasm"; then
  echo "FAIL [D.6-pos-wasm-parity]: Wasm32 warm early-cutoff != cold" >&2
  exit 1
fi

# 6b. Adversarial negative: adding global effect (impl Eq) in private core MUST invalidate app
printf '\nimpl Eq for Boxed {\n  fn equal(self : Boxed, other : Boxed) -> Bool { self.v == other.v }\n}\n' >> "$ENCAP_WS/core/src/lib.pion"
D6_EQ_TRACE=$(PION_CACHE_DIR="$CAS_D6_WARM" PION_CAS_TRACE=1 "$PIONC" build --release --jobs 2 "$ENCAP_WS/app" -o "$TMP_DIR/d6_eq_warm" 2>&1)
if ! printf '%s\n' "$D6_EQ_TRACE" | grep -q 'pkg=app MISS'; then
  echo "FAIL [D.6-neg-impl]: adding impl Eq in encapsulated core must invalidate app, got:\n$D6_EQ_TRACE" >&2
  exit 1
fi

# 6c. Adversarial negative: re-exporting core::Boxed in mid pub API MUST propagate future core sig edits to app
cat > "$ENCAP_WS/core/src/lib.pion" <<'EOF'
pub struct Boxed { pub v : Int }
pub fn f1(x : Int) -> Int { x + 1 }
pub fn f2(x : Int) -> Int { x + 2 }
pub fn f3(x : Int) -> Int { x + 3 }
pub fn f4(x : Int) -> Int { x + 4 }
pub fn compute(x : Int) -> Int { f1(x) + f2(x) }
EOF
printf '\npub fn expose_box(b : c::Boxed) -> Int { b.v }\n' >> "$ENCAP_WS/mid/src/lib.pion"
PION_CACHE_DIR="$CAS_D6_WARM" "$PIONC" build --release --jobs 2 "$ENCAP_WS/app" -o "$TMP_DIR/d6_reexp_0" >/dev/null
printf '\npub fn another_pub(x : Int) -> Int { x }\n' >> "$ENCAP_WS/core/src/lib.pion"
D6_REEXP_TRACE=$(PION_CACHE_DIR="$CAS_D6_WARM" PION_CAS_TRACE=1 "$PIONC" build --release --jobs 2 "$ENCAP_WS/app" -o "$TMP_DIR/d6_reexp_1" 2>&1)
if ! printf '%s\n' "$D6_REEXP_TRACE" | grep -q 'pkg=app MISS'; then
  echo "FAIL [D.6-neg-reexport]: editing re-exported core must invalidate app, got:\n$D6_REEXP_TRACE" >&2
  exit 1
fi

# 6d. Adversarial negative: privately swapping core -> core2 (same mid pub API) MUST invalidate app's init_consts
cat > "$ENCAP_WS/mid/pion.toml" <<'EOF'
[package]
name = "mid"
version = "0.1.0"

[dependencies]
core2 = { path = "../core2" }
EOF
cat > "$ENCAP_WS/mid/src/lib.pion" <<'EOF'
import "core2" as c
pub enum Mode { A, B, C }
pub fn m1(x : Int) -> Int { c::compute(x) }
pub fn m2(x : Int) -> Int { x * 2 }
pub fn m3(x : Int) -> Int { x * 3 }
pub fn m4(x : Int) -> Int { x * 4 }
pub fn pick_or[T](m : Mode, _v : T) -> Int {
  match m {
    Mode::A | Mode::B => 7
    Mode::C => 9
  }
}
EOF
D6_SWAP_TRACE=$(PION_CACHE_DIR="$CAS_D6_WARM" PION_CAS_TRACE=1 "$PIONC" build --release --jobs 2 "$ENCAP_WS/app" -o "$TMP_DIR/d6_swap_warm" 2>&1)
if ! printf '%s\n' "$D6_SWAP_TRACE" | grep -q 'pkg=app MISS' || [ "$("$TMP_DIR/d6_swap_warm")" != "59" ]; then
  echo "FAIL [D.6-neg-dep-swap]: swapping private dep core->core2 must rebuild app init_consts and output 59, got out='$("$TMP_DIR/d6_swap_warm")'\n$D6_SWAP_TRACE" >&2
  exit 1
fi

# 6e. Adversarial regression: generic string interpolation (`EInterp`) referencing `c::answer()` must retain import in stub
D6E_WS="$TMP_DIR/ws_d6e_interp"
mkdir -p "$D6E_WS/core/src" "$D6E_WS/mid/src" "$D6E_WS/app/src" "$TMP_DIR/d6e_warm" "$TMP_DIR/d6e_cold"
cat > "$D6E_WS/core/pion.toml" <<'EOF'
[package]
name = "core"
version = "0.1.0"
EOF
cat > "$D6E_WS/core/src/lib.pion" <<'EOF'
pub fn answer() -> Int { 42 }
pub fn c1() -> Int { 1 }
pub fn c2() -> Int { 2 }
pub fn c3() -> Int { 3 }
pub fn c4() -> Int { 4 }
EOF
cat > "$D6E_WS/mid/pion.toml" <<'EOF'
[package]
name = "mid"
version = "0.1.0"

[dependencies]
core = { path = "../core" }
EOF
cat > "$D6E_WS/mid/src/lib.pion" <<'EOF'
import "core" as c
pub fn m1() -> Int { 1 }
pub fn m2() -> Int { 2 }
pub fn m3() -> Int { 3 }
pub fn m4() -> Int { 4 }
pub fn fmt_ans[T](_v : T) -> String { "answer \{c::answer()}" }
EOF
cat > "$D6E_WS/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
mid = { path = "../mid" }
EOF
cat > "$D6E_WS/app/src/main.pion" <<'EOF'
import "mid" as m
pub fn main(world : World) -> Int {
  io_println(world, m::fmt_ans(1))
  0
}
EOF
CAS_D6E_WARM="$TMP_DIR/cas_d6e_warm"
CAS_D6E_COLD="$TMP_DIR/cas_d6e_cold"
mkdir -p "$CAS_D6E_WARM" "$CAS_D6E_COLD"
PION_CACHE_DIR="$CAS_D6E_WARM" "$PIONC" build --release --jobs 2 "$D6E_WS/app" -o "$TMP_DIR/d6e_warm/app0" >/dev/null
printf '\n// comment edit\n' >> "$D6E_WS/app/src/main.pion"
PION_CACHE_DIR="$CAS_D6E_WARM" "$PIONC" build --release --jobs 2 "$D6E_WS/app" -o "$TMP_DIR/d6e_warm/app" >/dev/null
PION_CACHE_DIR="$CAS_D6E_COLD" "$PIONC" build --release --jobs 2 "$D6E_WS/app" -o "$TMP_DIR/d6e_cold/app" >/dev/null
if ! cmp -s "$TMP_DIR/d6e_warm/app" "$TMP_DIR/d6e_cold/app" || [ "$("$TMP_DIR/d6e_warm/app")" != "answer 42" ]; then
  echo "FAIL [D.6e-interp]: warm != cold or wrong output '$("$TMP_DIR/d6e_warm/app")'" >&2
  exit 1
fi

# 6f. Adversarial regression (R1-red -> R3-green): parallel worker (`--jobs 2`) must preserve transitive global extern "C" across pruned hidden hop
# Uses >=8-element Int literal table so QBE allocates `pion_<pkg>_i32_literal_0` and probes exact symbol name dynamically.
D6F_WS="$TMP_DIR/ws_d6f_worker"
mkdir -p "$D6F_WS/leaf/src" "$D6F_WS/hidden/src" "$D6F_WS/mid/src" "$D6F_WS/words/src" "$D6F_WS/peer/src" "$D6F_WS/top/src" "$TMP_DIR/d6f_warm" "$TMP_DIR/d6f_cold" "$TMP_DIR/cas_d6f_probe"
cat > "$D6F_WS/leaf/pion.toml" <<'EOF'
[package]
name = "leaf"
version = "0.1.0"
EOF
cat > "$D6F_WS/leaf/src/lib.pion" <<'EOF'
pub fn l1() -> Int { 1 }
pub fn l2() -> Int { 2 }
pub fn l3() -> Int { 3 }
pub fn l4() -> Int { 4 }
EOF
cat > "$D6F_WS/hidden/pion.toml" <<'EOF'
[package]
name = "hidden"
version = "0.1.0"

[dependencies]
leaf = { path = "../leaf" }
EOF
cat > "$D6F_WS/hidden/src/lib.pion" <<'EOF'
import "leaf" as l
pub fn h1() -> Int { l::l1() }
pub fn h2() -> Int { 2 }
pub fn h3() -> Int { 3 }
pub fn h4() -> Int { 4 }
EOF
cat > "$D6F_WS/mid/pion.toml" <<'EOF'
[package]
name = "mid"
version = "0.1.0"

[dependencies]
hidden = { path = "../hidden" }
EOF
cat > "$D6F_WS/mid/src/lib.pion" <<'EOF'
import "hidden" as h
pub fn m1() -> Int { h::h1() }
pub fn m2() -> Int { 2 }
pub fn m3() -> Int { 3 }
pub fn m4() -> Int { 4 }
EOF
cat > "$D6F_WS/words/pion.toml" <<'EOF'
[package]
name = "words"
version = "0.1.0"

[dependencies]
mid = { path = "../mid" }
EOF
cat > "$D6F_WS/words/src/lib.pion" <<'EOF'
import "mid" as m
pub fn sum_words() -> Int {
  let arr = [10, 20, 30, 40, 50, 60, 70, 80]
  arr[0] + arr[7] + m::m1()
}
pub fn w1() -> Int { 1 }
pub fn w2() -> Int { 2 }
pub fn w3() -> Int { 3 }
pub fn w4() -> Int { 4 }
EOF
cat > "$D6F_WS/peer/pion.toml" <<'EOF'
[package]
name = "peer"
version = "0.1.0"

[dependencies]
mid = { path = "../mid" }
EOF
cat > "$D6F_WS/peer/src/lib.pion" <<'EOF'
import "mid" as m
pub fn peer_val() -> Int { m::m2() + 5 }
pub fn p1() -> Int { 1 }
pub fn p2() -> Int { 2 }
pub fn p3() -> Int { 3 }
pub fn p4() -> Int { 4 }
EOF
cat > "$D6F_WS/top/pion.toml" <<'EOF'
[package]
name = "top"
version = "0.1.0"

[dependencies]
words = { path = "../words" }
peer = { path = "../peer" }
EOF
cat > "$D6F_WS/top/src/main.pion" <<'EOF'
import "words" as w
import "peer" as p
pub fn main(world : World) -> Int {
  io_println(world, (w::sum_words() + p::peer_val()).to_string())
  0
}
EOF
# Pad words & peer past 64 KB worker dispatch threshold and probe exact `words` i32_literal_0 symbol
awk 'BEGIN { for (i = 0; i < 2200; i++) print "// worker_pad_line_" i "_0123456789abcdef" }' >> "$D6F_WS/words/src/lib.pion"
awk 'BEGIN { for (i = 0; i < 2200; i++) print "// worker_pad_line_" i "_0123456789abcdef" }' >> "$D6F_WS/peer/src/lib.pion"
PION_CACHE_DIR="$TMP_DIR/cas_d6f_probe" PION_KEEP_NATIVE_SSA=1 "$PIONC" build --release --jobs 1 "$D6F_WS/top" -o "$TMP_DIR/d6f_warm/probe" >/dev/null
D6F_SYM=$(grep -h -m1 -oE 'pion_[A-Za-z0-9_]*i32_literal_0' "$TMP_DIR/cas_d6f_probe"/ssa/*.ssa | head -n 1 || true)
if [ -z "$D6F_SYM" ]; then
  echo "FAIL [D.6f-probe]: failed to locate words i32_literal_0 symbol in probe SSA" >&2
  exit 1
fi
printf '\nextern "C" fn ext_lit() -> Int = "%s"\n' "$D6F_SYM" >> "$D6F_WS/leaf/src/lib.pion"
CAS_D6F_WARM="$TMP_DIR/cas_d6f_warm"
CAS_D6F_COLD="$TMP_DIR/cas_d6f_cold"
mkdir -p "$CAS_D6F_WARM" "$CAS_D6F_COLD"
PION_CACHE_DIR="$CAS_D6F_WARM" "$PIONC" build --release --jobs 2 "$D6F_WS/top" -o "$TMP_DIR/d6f_warm/top0" >/dev/null
printf '\n// touch words\n' >> "$D6F_WS/words/src/lib.pion"
printf '\n// touch peer\n' >> "$D6F_WS/peer/src/lib.pion"
PION_CACHE_DIR="$CAS_D6F_WARM" PION_STRICT_PARALLEL=1 "$PIONC" build --release --jobs 2 "$D6F_WS/top" -o "$TMP_DIR/d6f_warm/top" >/dev/null
PION_CACHE_DIR="$CAS_D6F_COLD" "$PIONC" build --release --jobs 2 "$D6F_WS/top" -o "$TMP_DIR/d6f_cold/top" >/dev/null
if ! cmp -s "$TMP_DIR/d6f_warm/top" "$TMP_DIR/d6f_cold/top" || [ "$("$TMP_DIR/d6f_warm/top")" != "98" ]; then
  echo "FAIL [D.6f-worker-global-extern]: warm parallel worker != cold or bad output '$("$TMP_DIR/d6f_warm/top")'" >&2
  exit 1
fi

# 6g. Adversarial regressions (split workspaces so pub does not mask priv):
#   - 6g-pub (R1-red -> R2/R3/R4-green): pub method default-param ordinary call (`x~ : Int = helper()`)
#   - 6g-priv (R1/R2-red -> R3/R4-green): private method default-param mutated `8 -> helper()`
# Both use `sink([1, 2, 3], l.same())` so a live RC temp precedes the same-named method call.
for D6G_MODE in pub priv; do
  D6G_WS="$TMP_DIR/ws_d6g_${D6G_MODE}"
  mkdir -p "$D6G_WS/leaf/src" "$D6G_WS/mid/src" "$D6G_WS/app/src" "$TMP_DIR/d6g_${D6G_MODE}_warm" "$TMP_DIR/d6g_${D6G_MODE}_cold"
  cat > "$D6G_WS/pion.toml" <<'EOF'
[workspace]
members = ["leaf", "mid", "app"]
EOF
  cat > "$D6G_WS/leaf/pion.toml" <<'EOF'
[package]
name = "leaf"
version = "0.1.0"
EOF
  if [ "$D6G_MODE" = "pub" ]; then
    cat > "$D6G_WS/leaf/src/lib.pion" <<'EOF'
pub struct D { pub v : Int }
pub fn helper() -> Int { 8 }
pub fn D::same(self : D, x~ : Int = helper()) -> Int { self.v + x }
EOF
  else
    cat > "$D6G_WS/leaf/src/lib.pion" <<'EOF'
pub struct D { pub v : Int }
pub fn helper() -> Int { 8 }
fn D::same(self : D, x~ : Int = 8) -> Int { self.v + x }
EOF
  fi
  cat > "$D6G_WS/mid/pion.toml" <<'EOF'
[package]
name = "mid"
version = "0.1.0"

[dependencies]
leaf = { path = "../leaf" }
EOF
  cat > "$D6G_WS/mid/src/lib.pion" <<'EOF'
pub fn mid() -> Int { 3 }
EOF
  cat > "$D6G_WS/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
mid = { path = "../mid" }
EOF
  cat > "$D6G_WS/app/src/lib.pion" <<'EOF'
import "mid"
struct L { v : Int }
fn L::same(self : L) -> Int { self.v }
fn sink(a : Array[Int], b : Int) -> Int { a[0] + b }
pub fn main(world : World) -> Int {
  let l = L::{ v: mid::mid() }
  io_println(world, sink([1, 2, 3], l.same()).to_string())
  0
}
EOF
  CAS_D6G_WARM="$TMP_DIR/cas_d6g_${D6G_MODE}_warm"
  CAS_D6G_COLD="$TMP_DIR/cas_d6g_${D6G_MODE}_cold"
  mkdir -p "$CAS_D6G_WARM" "$CAS_D6G_COLD"
  PION_CACHE_DIR="$CAS_D6G_WARM" PION_NO_WASM_OPT=1 "$PIONC" build --release --jobs 1 --target wasm32 "$D6G_WS/app" -o "$TMP_DIR/d6g_${D6G_MODE}_warm/init.wasm" >/dev/null
  if [ "$D6G_MODE" = "pub" ]; then
    printf '\n// app edit\n' >> "$D6G_WS/app/src/lib.pion"
  else
    cat > "$D6G_WS/leaf/src/lib.pion" <<'EOF'
pub struct D { pub v : Int }
pub fn helper() -> Int { 8 }
fn D::same(self : D, x~ : Int = helper()) -> Int { self.v + x }
pub fn unrelated_public() -> Int { 5 }
EOF
  fi
  PION_CACHE_DIR="$CAS_D6G_WARM" PION_NO_WASM_OPT=1 "$PIONC" build --release --jobs 1 --target wasm32 "$D6G_WS/app" -o "$TMP_DIR/d6g_${D6G_MODE}_warm/app.wasm" >/dev/null
  PION_CACHE_DIR="$CAS_D6G_COLD" PION_NO_WASM_OPT=1 "$PIONC" build --release --jobs 1 --target wasm32 "$D6G_WS/app" -o "$TMP_DIR/d6g_${D6G_MODE}_cold/app.wasm" >/dev/null
  if ! cmp -s "$TMP_DIR/d6g_${D6G_MODE}_warm/app.wasm" "$TMP_DIR/d6g_${D6G_MODE}_cold/app.wasm"; then
    echo "FAIL [D.6g-${D6G_MODE}-default-call]: Wasm32 warm != cold for ${D6G_MODE} default-param ordinary call" >&2
    exit 1
  fi
done

# 6h. Adversarial regression (R1/R2/R3-red -> R4-green):
# post-declaration + multi-space `import  "origin" as ghost` colliding with private dep `ghost`
# must produce byte-identical JSON diagnostics & fixits on BOTH `check --json` and `build`.
D6H_WS="$TMP_DIR/ws_d6h_alias_diag"
mkdir -p "$D6H_WS/origin/src" "$D6H_WS/ghost/src" "$D6H_WS/mid/src" "$D6H_WS/app/src"
cat > "$D6H_WS/origin/pion.toml" <<'EOF'
[package]
name = "origin"
version = "0.1.0"
EOF
cat > "$D6H_WS/origin/src/lib.pion" <<'EOF'
pub struct Item { pub v : Int }
pub fn take_item(x : Item) -> Int { x.v }
pub fn o1() -> Int { 1 }
pub fn o2() -> Int { 2 }
pub fn o3() -> Int { 3 }
pub fn o4() -> Int { 4 }
EOF
cat > "$D6H_WS/ghost/pion.toml" <<'EOF'
[package]
name = "ghost"
version = "0.1.0"
EOF
cat > "$D6H_WS/ghost/src/lib.pion" <<'EOF'
pub fn g1() -> Int { 1 }
pub fn g2() -> Int { 2 }
pub fn g3() -> Int { 3 }
pub fn g4() -> Int { 4 }
EOF
cat > "$D6H_WS/mid/pion.toml" <<'EOF'
[package]
name = "mid"
version = "0.1.0"

[dependencies]
ghost = { path = "../ghost" }
EOF
cat > "$D6H_WS/mid/src/lib.pion" <<'EOF'
import "ghost" as g
pub fn m1() -> Int { g::g1() }
pub fn m2() -> Int { 2 }
pub fn m3() -> Int { 3 }
pub fn m4() -> Int { 4 }
EOF
cat > "$D6H_WS/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
origin = { path = "../origin" }
mid = { path = "../mid" }
EOF
cat > "$D6H_WS/app/src/main.pion" <<'EOF'
fn marker() -> Int { 0 }
import  "origin" as ghost
import "mid" as m
pub fn main() -> Int {
  let _ = marker() + m::m1()
  ghost::take_item(ghost::Item::{ v: 1 })
}
EOF
CAS_D6H_WARM="$TMP_DIR/cas_d6h_warm"
CAS_D6H_COLD="$TMP_DIR/cas_d6h_cold"
mkdir -p "$CAS_D6H_WARM" "$CAS_D6H_COLD"
PION_CACHE_DIR="$CAS_D6H_WARM" "$PIONC" build --jobs 2 "$D6H_WS/app" -o "$TMP_DIR/d6h_ok" >/dev/null
PION_CACHE_DIR="$CAS_D6H_WARM" "$PIONC" check --jobs 2 "$D6H_WS/app" >/dev/null
cat > "$D6H_WS/app/src/main.pion" <<'EOF'
fn marker() -> Int { 0 }
import  "origin" as ghost
import "mid" as m
pub fn main() -> Int {
  let _ = marker() + m::m1()
  ghost::take_item(123)
}
EOF
D6H_CHK_WARM=$(PION_CACHE_DIR="$CAS_D6H_WARM" "$PIONC" check --json --jobs 2 "$D6H_WS/app" 2>&1 || true)
D6H_CHK_COLD=$(PION_CACHE_DIR="$CAS_D6H_COLD" "$PIONC" check --json --jobs 2 "$D6H_WS/app" 2>&1 || true)
if [ "$D6H_CHK_WARM" != "$D6H_CHK_COLD" ] || ! printf '%s\n' "$D6H_CHK_WARM" | grep -q 'E_TYPE_MISMATCH'; then
  echo "FAIL [D.6h-check-alias-diag]: warm vs cold check JSON diagnostics diverged:\nWARM=$D6H_CHK_WARM\nCOLD=$D6H_CHK_COLD" >&2
  exit 1
fi
D6H_BLD_WARM=$(PION_CACHE_DIR="$CAS_D6H_WARM" "$PIONC" build --jobs 2 "$D6H_WS/app" -o "$TMP_DIR/d6h_err_w" 2>&1 || true)
D6H_BLD_COLD=$(PION_CACHE_DIR="$CAS_D6H_COLD" "$PIONC" build --jobs 2 "$D6H_WS/app" -o "$TMP_DIR/d6h_err_c" 2>&1 || true)
if [ "$D6H_BLD_WARM" != "$D6H_BLD_COLD" ] || ! printf '%s\n' "$D6H_BLD_WARM" | grep -q 'E_TYPE_MISMATCH'; then
  echo "FAIL [D.6h-build-alias-diag]: warm vs cold build JSON diagnostics diverged:\nWARM=$D6H_BLD_WARM\nCOLD=$D6H_BLD_COLD" >&2
  exit 1
fi
# 6h-2 (R4-red -> R5-green): alias equal to another transitive package's canonical id (`ghost__<8hex>`)
# must NOT be rewritten a second time by sequential display-map replacement.
GHOST_CID=$(printf 'path|../ghost|ghost' | python3 -c 'import hashlib,sys; print("ghost__" + hashlib.sha256(sys.stdin.read().encode()).hexdigest()[:8])')
cat > "$D6H_WS/app/src/main.pion" <<EOF
import "origin" as ${GHOST_CID}
import "mid" as m
pub fn main() -> Int {
  let _ = m::m1()
  ${GHOST_CID}::take_item(123)
}
EOF
D6H2_WARM=$(PION_CACHE_DIR="$CAS_D6H_WARM" "$PIONC" build --jobs 2 "$D6H_WS/app" -o "$TMP_DIR/d6h2_err_w" 2>&1 || true)
D6H2_COLD=$(PION_CACHE_DIR="$CAS_D6H_COLD" "$PIONC" build --jobs 2 "$D6H_WS/app" -o "$TMP_DIR/d6h2_err_c" 2>&1 || true)
if [ "$D6H2_WARM" != "$D6H2_COLD" ] || ! printf '%s\n' "$D6H2_WARM" | grep -q "${GHOST_CID}::Item"; then
  echo "FAIL [D.6h-canon-alias-diag]: warm vs cold canon-id alias diagnostics diverged:\nWARM=$D6H2_WARM\nCOLD=$D6H2_COLD" >&2
  exit 1
fi

# 6j (R4-red -> R5-green): backward-compatible undeclared transitive `import "leaf"` (app -> mid -> leaf
# where mid does not expose leaf) must build cleanly AND invalidate app's CAS check/build when leaf's signature changes.
D6J_WS="$TMP_DIR/ws_d6j_trans_import"
mkdir -p "$D6J_WS/leaf/src" "$D6J_WS/mid/src" "$D6J_WS/app/src" "$TMP_DIR/d6j_out"
cat > "$D6J_WS/leaf/pion.toml" <<'EOF'
[package]
name = "leaf"
version = "0.1.0"
EOF
cat > "$D6J_WS/leaf/src/lib.pion" <<'EOF'
pub fn answer() -> Int { 42 }
pub fn l2() -> Int { 2 }
pub fn l3() -> Int { 3 }
pub fn l4() -> Int { 4 }
EOF
cat > "$D6J_WS/mid/pion.toml" <<'EOF'
[package]
name = "mid"
version = "0.1.0"

[dependencies]
leaf = { path = "../leaf" }
EOF
cat > "$D6J_WS/mid/src/lib.pion" <<'EOF'
import "leaf"
pub fn m1() -> Int { leaf::l2() }
pub fn m2() -> Int { 2 }
pub fn m3() -> Int { 3 }
pub fn m4() -> Int { 4 }
EOF
cat > "$D6J_WS/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
mid = { path = "../mid" }
EOF
cat > "$D6J_WS/app/src/main.pion" <<'EOF'
import "mid"
import "leaf"
pub fn main(world : World) -> Int {
  io_println(world, (mid::m1() + leaf::answer()).to_string())
  0
}
EOF
CAS_D6J_WARM="$TMP_DIR/cas_d6j_warm"
CAS_D6J_COLD="$TMP_DIR/cas_d6j_cold"
mkdir -p "$CAS_D6J_WARM" "$CAS_D6J_COLD"
PION_CACHE_DIR="$CAS_D6J_WARM" "$PIONC" check --jobs 2 "$D6J_WS/app" >/dev/null
PION_CACHE_DIR="$CAS_D6J_WARM" "$PIONC" build --jobs 2 "$D6J_WS/app" -o "$TMP_DIR/d6j_out/app1" >/dev/null
if [ "$("$TMP_DIR/d6j_out/app1")" != "44" ]; then
  echo "FAIL [D.6j-trans-import]: initial output != 44" >&2
  exit 1
fi
cat > "$D6J_WS/leaf/src/lib.pion" <<'EOF'
pub fn answer(n : Int) -> Int { 42 + n }
pub fn l2() -> Int { 2 }
pub fn l3() -> Int { 3 }
pub fn l4() -> Int { 4 }
EOF
set +e
PION_CACHE_DIR="$CAS_D6J_WARM" "$PIONC" check --jobs 2 "$D6J_WS/app" >/dev/null 2>&1
D6J_CHK_RC=$?
PION_CACHE_DIR="$CAS_D6J_WARM" "$PIONC" build --jobs 2 "$D6J_WS/app" -o "$TMP_DIR/d6j_out/app2" >/dev/null 2>&1
D6J_BLD_RC=$?
set -e
if [ "$D6J_CHK_RC" -eq 0 ] || [ "$D6J_BLD_RC" -eq 0 ]; then
  echo "FAIL [D.6j-trans-import-inval]: expected warm check & build to fail after leaf sig break (chk=$D6J_CHK_RC bld=$D6J_BLD_RC)" >&2
  exit 1
fi

# 6i. Adversarial regression (R2-red -> R3-green): valid 0-byte empty stub (generic-only leaf)
# MUST NOT trigger worker exit-86 fallback under PION_STRICT_PARALLEL=1 with 2 >64 KB sibling MISSes.
D6I_WS="$TMP_DIR/ws_d6i_empty_stub"
mkdir -p "$D6I_WS/leaf/src" "$D6I_WS/sib1/src" "$D6I_WS/sib2/src" "$D6I_WS/top/src" "$TMP_DIR/d6i_out"
cat > "$D6I_WS/leaf/pion.toml" <<'EOF'
[package]
name = "leaf"
version = "0.1.0"
EOF
cat > "$D6I_WS/leaf/src/lib.pion" <<'EOF'
pub fn id[T](x : T) -> T { x }
EOF
cat > "$D6I_WS/sib1/pion.toml" <<'EOF'
[package]
name = "sib1"
version = "0.1.0"

[dependencies]
leaf = { path = "../leaf" }
EOF
cat > "$D6I_WS/sib1/src/lib.pion" <<'EOF'
import "leaf" as l
pub fn v1() -> Int { l::id(11) }
EOF
cat > "$D6I_WS/sib2/pion.toml" <<'EOF'
[package]
name = "sib2"
version = "0.1.0"

[dependencies]
leaf = { path = "../leaf" }
EOF
cat > "$D6I_WS/sib2/src/lib.pion" <<'EOF'
import "leaf" as l
pub fn v2() -> Int { l::id(22) }
EOF
cat > "$D6I_WS/top/pion.toml" <<'EOF'
[package]
name = "top"
version = "0.1.0"

[dependencies]
sib1 = { path = "../sib1" }
sib2 = { path = "../sib2" }
EOF
cat > "$D6I_WS/top/src/main.pion" <<'EOF'
import "sib1" as s1
import "sib2" as s2
pub fn main(world : World) -> Int {
  io_println(world, (s1::v1() + s2::v2()).to_string())
  0
}
EOF
awk 'BEGIN { for (i = 0; i < 2200; i++) print "// empty_stub_pad_" i "_0123456789abcdef" }' >> "$D6I_WS/sib1/src/lib.pion"
awk 'BEGIN { for (i = 0; i < 2200; i++) print "// empty_stub_pad_" i "_0123456789abcdef" }' >> "$D6I_WS/sib2/src/lib.pion"
CAS_D6I="$TMP_DIR/cas_d6i"
mkdir -p "$CAS_D6I"
PION_CACHE_DIR="$CAS_D6I" "$PIONC" build --release --jobs 2 "$D6I_WS/top" -o "$TMP_DIR/d6i_out/top0" >/dev/null
printf '\n// touch sib1\n' >> "$D6I_WS/sib1/src/lib.pion"
printf '\n// touch sib2\n' >> "$D6I_WS/sib2/src/lib.pion"
PION_CACHE_DIR="$CAS_D6I" PION_STRICT_PARALLEL=1 "$PIONC" build --release --jobs 2 "$D6I_WS/top" -o "$TMP_DIR/d6i_out/top" >/dev/null
if [ "$("$TMP_DIR/d6i_out/top")" != "33" ]; then
  echo "FAIL [D.6i-empty-stub-strict-parallel]: unexpected output '$("$TMP_DIR/d6i_out/top")'" >&2
  exit 1
fi
echo "Contract D (overlapped QBE workers build/test CAS parity + zero .o on error + slot-reservation livelock + cold/warm CAS hermeticity & loc/syms parity + encapsulation early-cutoff): OK"

echo "PASS: ws_parallel_build (Contract A, Contract B, Contract C & Contract D)"
