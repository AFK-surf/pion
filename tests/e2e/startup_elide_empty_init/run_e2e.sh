#!/bin/sh
# E2E: `main` skips the `init_consts` of a package that initializes no
# constant of its own (`// @pion-no-runtime-init`), keeps those of the packages
# behind it, and a warm CAS rebuilds importers when that package gains one.
#
# Usage: sh tests/e2e/startup_elide_empty_init/run_e2e.sh <pionc>
set -eu
. "$(dirname -- "$0")/../lib.sh"

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  *) PIONC="$(CDPATH= cd -- "$(dirname -- "$PIONC")" && pwd)/$(basename -- "$PIONC")" ;;
esac

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"

fail() {
  echo "FAIL (startup_elide_empty_init): $*" >&2
  exit 1
}

echo "=== E2E: main skips init_consts of packages without runtime constants ==="

WS="$TMP_DIR/ws"
mkdir -p "$WS/leaf/src" "$WS/mid/src" "$WS/app/src"
wf > "$WS/pion.toml" <<'EOF'
[workspace]
members = ["leaf", "mid", "app"]
EOF
wf > "$WS/leaf/pion.toml" <<'EOF'
[package]
name = "leaf"
version = "0.1.0"
EOF
wf > "$WS/leaf/src/lib.pion" <<'EOF'
pub let RT : Array[Int] = [100, 20]
pub fn leaf_sum() -> Int { RT[0] + RT[1] }
EOF
wf > "$WS/mid/pion.toml" <<'EOF'
[package]
name = "mid"
version = "0.1.0"

[dependencies]
leaf = { path = "../leaf" }
EOF
wf > "$WS/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
mid = { path = "../mid" }
EOF
wf > "$WS/app/src/main.pion" <<'EOF'
import "mid"
pub fn main(world : World) -> Int {
  io_println(world, mid::mid_v().to_string())
  0
}
EOF

MID_STATIC='import "leaf"
pub let K : Int = 3
pub let NAME : String = "mid"
pub let TAB : ImmArray[Int] = [1, -2, 3]'

# main_inits <ssa>: the `init_consts` calls of `$main`, one per line.
main_inits() {
  awk '/^export function w \$main\(/{f=1} f&&/init_consts\(\)/{print $2} f&&/^}/{exit}' "$1"
}

# step <name> <mid body> <expected output> <mid called: yes|no>
step() {
  printf '%s\n' "$2" > "$WS/mid/src/lib.pion"
  "$PIONC" build --release -o "$TMP_DIR/$1.bin" "$WS/app" > "$TMP_DIR/$1.log" 2>&1 || { cat "$TMP_DIR/$1.log" >&2; fail "$1: build"; }
  OUT="$("$TMP_DIR/$1.bin" | tr -d '\r')"
  [ "$OUT" = "$3" ] || fail "$1: printed '$OUT', expected '$3'"
  "$PIONC" build --release --emit-ssa "$TMP_DIR/$1.ssa" "$WS/app" > "$TMP_DIR/$1.ssa.log" 2>&1 || { cat "$TMP_DIR/$1.ssa.log" >&2; fail "$1: emit-ssa"; }
  INITS="$(main_inits "$TMP_DIR/$1.ssa")"
  printf '%s\n' "$INITS" | grep -q '_leaf_' || fail "$1: main does not initialize leaf: $INITS"
  if [ "$4" = yes ]; then
    printf '%s\n' "$INITS" | grep -q '_mid_' || fail "$1: main skips mid: $INITS"
  else
    if printf '%s\n' "$INITS" | grep -q '_mid_'; then fail "$1: main still calls mid: $INITS"; fi
  fi
  echo "  [ok] $1"
}

# 1. `mid` has only static constants: skipped, `leaf` still initialized first.
step static "$MID_STATIC
pub fn mid_v() -> Int { leaf::leaf_sum() + K + TAB[2] + NAME.length() }" 129 no

# 2. Same warm CAS: `mid` gains a private runtime constant. Its stub, and so
#    the codegen keys of its importers, change: `main` initializes it again.
step flip "$MID_STATIC
let RT2 : Array[Int] = [40, 2]
pub fn mid_v() -> Int { leaf::leaf_sum() + K + TAB[2] + NAME.length() + RT2[0] + RT2[1] }" 171 yes

# 3. And back: the call goes away again.
step back "$MID_STATIC
pub fn mid_v() -> Int { leaf::leaf_sum() + K + TAB[2] + NAME.length() }" 129 no

# 4. A source comment cannot claim the stub-only mark.
step spoof "// @pion-no-runtime-init
$MID_STATIC
let RT2 : Array[Int] = [40, 2]
pub fn mid_v() -> Int { leaf::leaf_sum() + RT2[0] }" 160 yes

# 5. A private `FixedArray` publishes its owner at run time: never skipped.
step fixed "$MID_STATIC
let FA : FixedArray[Int] = [5, 6]
pub fn mid_v() -> Int {
  FA[0] = FA[0] + 1
  leaf::leaf_sum() + FA[0] + FA[1]
}" 132 yes

# 6. An empty table of a non-static element type is runtime-initialized.
step empty_nested "$MID_STATIC
pub let EN : ImmArray[ImmArray[String]] = []
pub fn mid_v() -> Int { leaf::leaf_sum() + EN.length() }" 120 yes

# 7. Wasm32 builds the skipped package's importers too.
printf '%s\n' "$MID_STATIC
pub fn mid_v() -> Int { leaf::leaf_sum() + K + TAB[2] + NAME.length() }" > "$WS/mid/src/lib.pion"
"$PIONC" build --release --target wasm32 -o "$TMP_DIR/app.wasm" "$WS/app" > "$TMP_DIR/wasm.log" 2>&1 || { cat "$TMP_DIR/wasm.log" >&2; fail "wasm32 build"; }
[ -s "$TMP_DIR/app.wasm" ] || fail "wasm32: no output"
echo "  [ok] wasm32"
printf '%s\n' "$MID_STATIC
pub let EN : ImmArray[ImmArray[String]] = ImmArray::new()
pub fn mid_v() -> Int { leaf::leaf_sum() + EN.length() }" > "$WS/mid/src/lib.pion"
"$PIONC" build --release --target wasm32 -o "$TMP_DIR/app2.wasm" "$WS/app" > "$TMP_DIR/wasm2.log" 2>&1 || { cat "$TMP_DIR/wasm2.log" >&2; fail "wasm32 build (empty nested table)"; }
echo "  [ok] wasm32 empty nested table"

echo "[PASS] startup_elide_empty_init"
