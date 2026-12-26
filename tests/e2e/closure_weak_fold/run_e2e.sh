#!/bin/sh
# Capturing closures with the same body share one function: within a package
# always, and across packages as one `weak function $pion_clo_h<hash>` when every
# symbol the body names is global (runtime, another package's functions,
# content-named literals). A closure that calls a package-private function stays
# local to its package even when another package has the same text with its own
# private function of that name. Output of the 3-package program (dev, --release,
# Wasm32) and the per-package SSA.
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"
mkdir -p "$PION_CACHE_DIR" "$TMP_DIR/base/src" "$TMP_DIR/mid/src" "$TMP_DIR/app/src"

fail() {
  echo "FAIL: closure_weak_fold: $*" >&2
  exit 1
}

cat > "$TMP_DIR/base/pion.toml" <<'EOF'
[package]
name = "base"
version = "0.1.0"
EOF
cat > "$TMP_DIR/base/src/lib.pion" <<'EOF'
pub fn scale(x : Int) -> Int {
  if x <= 0 { 0 } else { scale(x - 1) + 3 }
}
EOF

cat > "$TMP_DIR/mid/pion.toml" <<EOF
[package]
name = "mid"
version = "0.1.0"

[dependencies]
base = { path = "$TMP_DIR/base" }
EOF
cat > "$TMP_DIR/mid/src/lib.pion" <<'EOF'
import "base"

fn bump(x : Int) -> Int {
  if x <= 0 { 1 } else { bump(x - 1) + 1 }
}

pub fn tag(s : String, n : Int) -> () -> String {
  fn() { s + ":" + base::scale(n).to_string() }
}

pub fn step(n : Int) -> () -> Int {
  fn() { bump(n) }
}
EOF

cat > "$TMP_DIR/app/pion.toml" <<EOF
[package]
name = "app"
version = "0.1.0"

[dependencies]
base = { path = "$TMP_DIR/base" }
mid = { path = "$TMP_DIR/mid" }
EOF
cat > "$TMP_DIR/app/src/main.pion" <<'EOF'
import "base"
import "mid"

fn bump(x : Int) -> Int {
  if x <= 0 { 100 } else { bump(x - 1) + 100 }
}

fn tag(s : String, n : Int) -> () -> String {
  fn() { s + ":" + base::scale(n).to_string() }
}

fn tag2(s : String, n : Int) -> () -> String {
  fn() { s + ":" + base::scale(n).to_string() }
}

fn step(n : Int) -> () -> Int {
  fn() { bump(n) }
}

pub fn main(world : World) -> Int {
  let fs = [mid::tag("m", 2), tag("a", 3), tag2("b", 4)]
  for f in fs {
    io_println(world, f())
  }
  io_println(world, mid::step(2)().to_string() + " " + step(2)().to_string())
  0
}
EOF

printf 'm:6\na:9\nb:12\n3 300\n' > "$TMP_DIR/expected.txt"
for mode in --dev --release; do
  "$PIONC" build "$mode" -o "$TMP_DIR/app_bin" "$TMP_DIR/app" || fail "build $mode"
  "$TMP_DIR/app_bin" > "$TMP_DIR/out.txt" || fail "run $mode"
  cmp -s "$TMP_DIR/expected.txt" "$TMP_DIR/out.txt" || {
    diff -u "$TMP_DIR/expected.txt" "$TMP_DIR/out.txt" >&2 || :
    fail "output $mode"
  }
done

# One weak `tag` body defined by both packages; `step` stays one local body per package.
# (`--emit-ssa` writes every package's SSA, one after the other.)
"$PIONC" build --emit-ssa "$TMP_DIR/all.ssa" "$TMP_DIR/app" >/dev/null || fail "emit-ssa"
python3 - "$TMP_DIR/all.ssa" <<'PY' || fail "SSA shape"
import re, sys
ssa = open(sys.argv[1]).read()
fns = re.findall(r"^((?:weak )?function l \$(pion_clo_\w+)\(l %env\) \{\n.*?^\})", ssa, re.S | re.M)
weak = {}
local = []
for text, name in fns:
    if "scale(" in text:
        assert text.startswith("weak function") and re.fullmatch(r"pion_clo_h[0-9a-f]{32}", name), text
        weak[name] = weak.get(name, 0) + 1
    elif "bump(" in text:
        assert not text.startswith("weak") and not name.startswith("pion_clo_h"), text
        local.append(name)
# mid's tag and app's tag / tag2: one body per package object, the same weak name in both.
assert len(weak) == 1 and list(weak.values()) == [2], weak
assert len(local) == 2, local
print("[PASS] closure_weak_fold SSA: weak %s x2, %d local bodies" % (list(weak)[0], len(local)))
PY

if command -v node >/dev/null 2>&1; then
  "$PIONC" run --target wasm32 "$TMP_DIR/app" > "$TMP_DIR/out.txt" || fail "wasm32 run"
  cmp -s "$TMP_DIR/expected.txt" "$TMP_DIR/out.txt" || {
    diff -u "$TMP_DIR/expected.txt" "$TMP_DIR/out.txt" >&2 || :
    fail "output wasm32"
  }
else
  echo "NOTE: node unavailable; skipping wasm32 run"
fi
echo "[PASS] closure_weak_fold (dev + release + wasm32)"
