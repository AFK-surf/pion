#!/bin/sh
# P142 E2E: link-level early cutoff. An edit that leaves every object
# byte-identical reuses the cached executable (bin HIT); an edit that reaches
# codegen, including a shifted panic line, must relink (bin MISS).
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

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"
export PION_TRACE_CAS=1
mkdir -p "$PION_CACHE_DIR" "$TMP_DIR/app/src"
cat > "$TMP_DIR/app/pion.toml" <<'TOML'
[package]
name = "app"
version = "0.1.0"
TOML
SRC="$TMP_DIR/app/src/main.pion"
cat > "$SRC" <<'PION'
fn check(x : Int) -> Int {
  if x > 3 {
    abort("too big")
  }
  x
}

pub fn main(world : World) -> Int {
  io_println(world, check(world_args(world).length() + 5).to_string())
  0
}
PION

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

# build <slot> <expected bin trace word: MISS | HIT>
build() {
  mkdir -p "$TMP_DIR/$1"
  "$PIONC" build --release -o "$TMP_DIR/$1/app" "$TMP_DIR/app" 2> "$TMP_DIR/$1.trace" || fail "build $1"
  grep -q "\] bin=app $2 key=" "$TMP_DIR/$1.trace" || {
    cat "$TMP_DIR/$1.trace" >&2
    fail "$1: expected bin $2"
  }
}

bin_key() {
  sed -n 's/.*\] bin=app [A-Z]* key=\([0-9a-f]*\).*/\1/p' "$TMP_DIR/$1.trace" | tail -n 1
}

# Compare two executables byte-for-byte. On Darwin, `ld` signs the MISS link
# while a CAS HIT re-signs via `codesign --force --sign -`, producing different
# `LC_CODE_SIGNATURE` blobs over identical Mach-O code/data; strip signatures
# on temp copies before comparing.
same_bin() {
  if [ "$(uname -s)" = "Darwin" ]; then
    cp "$TMP_DIR/$1/app" "$TMP_DIR/$1.unsigned"
    cp "$TMP_DIR/$2/app" "$TMP_DIR/$2.unsigned"
    codesign --remove-signature "$TMP_DIR/$1.unsigned" 2>/dev/null || true
    codesign --remove-signature "$TMP_DIR/$2.unsigned" 2>/dev/null || true
    cmp -s "$TMP_DIR/$1.unsigned" "$TMP_DIR/$2.unsigned"
  else
    cmp -s "$TMP_DIR/$1/app" "$TMP_DIR/$2/app"
  fi
}

panic_line() {
  "$TMP_DIR/$1/app" > /dev/null 2> "$TMP_DIR/$1.err" && fail "$1 should panic"
  sed -n 's/^pion panic at app\/src\/main.pion:\([0-9]*\): too big$/\1/p' "$TMP_DIR/$1.err"
}

build b1 MISS
[ "$(panic_line b1)" = "3" ] || fail "b1 panic line"

# 1. A trailing comment changes the source but no object byte.
printf '// trailing comment\n' >> "$SRC"
build b2 HIT
[ "$(bin_key b1)" = "$(bin_key b2)" ] || fail "b2 must hit the same bin key as b1"
same_bin b1 b2 || fail "b2 must be the cached b1"
[ "$(panic_line b2)" = "3" ] || fail "b2 panic line"

# 2. A leading comment shifts the panic line baked into the SSA: never reuse.
sed -i.bak '1i\
// leading comment shifts every line' "$SRC"
build b3 MISS
[ "$(panic_line b3)" = "4" ] || fail "b3 must report the shifted panic line 4"

# 3. A test block is stripped from release builds: same objects as b3.
printf 'test "t" {\n  debug_assert(check(1) == 1, "c")\n}\n' >> "$SRC"
build b4 HIT
[ "$(bin_key b3)" = "$(bin_key b4)" ] || fail "b4 must hit the same bin key as b3"
same_bin b3 b4 || fail "b4 must be the cached b3"
[ "$(panic_line b4)" = "4" ] || fail "b4 panic line"

# 4. A constant change reaches codegen: relink with the new behaviour.
sed -i.bak 's/x > 3/x > 30/' "$SRC"
build b5 MISS
[ "$("$TMP_DIR/b5/app")" = "6" ] || fail "b5 output"

# 5. One CAS entry per distinct executable (b1/b2 share one, b3/b4 another, b5).
[ "$(ls -1 "$PION_CACHE_DIR/bin" | wc -l | tr -d ' ')" = "3" ] || fail "expected 3 bin entries"

echo "[PASS] p142 link-level content cutoff (comment/test-block reuse, shifted panic line and constant edits relink)"
