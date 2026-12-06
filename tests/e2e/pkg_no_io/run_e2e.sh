#!/bin/sh
set -eu

# Package-level `[no_io] enabled = true` (alias `[render_thread]`) E2E:
#   1. a real package with the switch fails `pionc check` with E_NO_IO_VIOLATION
#      at the exact on-disk line when a production source does IO;
#   2. the fixed package passes `check`, `fmt --check`, `lint` and `test` (its
#      `*_test.pion` files are not subject to the switch and may use `World`);
#   3. a dependent app without the switch builds and runs against it;
#   4. the `[render_thread]` alias gates the same way; `false` turns it off.

PIONC="${1:?usage: run_e2e.sh <pionc>}"
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"
mkdir -p "$PION_CACHE_DIR"

UI="$TMP_DIR/ui"
APP="$TMP_DIR/app"
mkdir -p "$UI/src" "$APP/src"

write_toml() {
  printf '[package]\nname = "ui"\nversion = "0.1.0"\n\n[%s]\nenabled = %s\n' "$1" "$2" > "$UI/pion.toml"
}

cat > "$UI/src/view.pion" <<'PION'
///|
pub struct View {
  width : Int
}

///|
pub fn View::layout(self : View, cols : Int) -> Int {
  let cell = fn(i : Int) -> Int { i * 2 }
  self.width / cols + cell(1)
}

///|
pub fn render(v : View, ch : Channel[Int]) -> Int {
  let n = v.layout(4)
  let _ = ch.send(n)
  n
}
PION

cat > "$UI/src/view_test.pion" <<'PION'
///|
fn log_line(world : World, s : String) -> Unit {
  io_println(world, s)
}

///|
test "render" {
  let ch : Channel[Int] = Channel::new(1)
  debug_assert(render(View::{ width: 40 }, ch) == 12, "render")
}
PION

cat > "$APP/pion.toml" <<'TOML'
[package]
name = "app"
version = "0.1.0"

[dependencies]
ui = { path = "../ui" }
TOML

cat > "$APP/src/main.pion" <<'PION'
///|
import "ui"

///|
pub fn main(world : World) -> Int {
  let ch : Channel[Int] = Channel::new(1)
  let n = ui::render(ui::View::{ width: 80 }, ch)
  io_println(world, "pkg_no_io n=" + n.to_string() + " got=" + ch.recv().unwrap_or(0).to_string())
  0
}
PION

expect_violation() {
  label="$1"
  rc=0
  OUT=$("$PIONC" check --json "$UI") || rc=$?
  if [ "$rc" -eq 0 ] || ! printf '%s' "$OUT" | grep -q '"ok":false' ||
    ! printf '%s' "$OUT" | grep -q '"code":"E_NO_IO_VIOLATION"' ||
    ! printf '%s' "$OUT" | grep -q '"line":8,'; then
    echo "FAIL: pkg_no_io $label: expected E_NO_IO_VIOLATION at view.pion:8 (rc=$rc): $OUT" >&2
    exit 1
  fi
  if printf '%s' "$OUT" | grep -q '"edits":\[{'; then
    echo "FAIL: pkg_no_io $label: E_NO_IO_VIOLATION must carry no edits: $OUT" >&2
    exit 1
  fi
  echo "pkg_no_io $label -> rc=$rc E_NO_IO_VIOLATION at line 8"
}

expect_ok() {
  label="$1"
  OUT=$("$PIONC" check --json "$UI")
  printf '%s' "$OUT" | grep -q '"ok":true' || {
    echo "FAIL: pkg_no_io $label: expected check ok: $OUT" >&2
    exit 1
  }
  echo "pkg_no_io $label -> ok"
}

# 1. `[no_io] enabled = true`: IO inside a method's closure is rejected.
write_toml no_io true
cp "$UI/src/view.pion" "$TMP_DIR/view.good"
sed 's/  let cell = fn(i : Int) -> Int { i \* 2 }/  let cell = fn(i : Int) -> Int { io_println("tick"); i * 2 }/' "$TMP_DIR/view.good" > "$UI/src/view.pion"
grep -q 'io_println("tick")' "$UI/src/view.pion" || { echo "FAIL: pkg_no_io fixture edit" >&2; exit 1; }
expect_violation "[no_io] check"

# 2. Fixed: check, fmt, lint, test (test file keeps `World`).
cp "$TMP_DIR/view.good" "$UI/src/view.pion"
expect_ok "[no_io] fixed check"
FMT_OUT=$("$PIONC" fmt --check --json "$UI")
printf '%s' "$FMT_OUT" | grep -q '"ok":true' || { echo "FAIL: pkg_no_io fmt --check: $FMT_OUT" >&2; exit 1; }
LINT_OUT=$("$PIONC" lint --json "$UI")
printf '%s' "$LINT_OUT" | grep -q '"ok":true' || { echo "FAIL: pkg_no_io lint: $LINT_OUT" >&2; exit 1; }
cmp -s "$TMP_DIR/view.good" "$UI/src/view.pion" || { echo "FAIL: pkg_no_io lint modified view.pion" >&2; exit 1; }
TEST_OUT=$("$PIONC" test --json "$UI")
if ! printf '%s' "$TEST_OUT" | grep -q '"ok":true' || ! printf '%s' "$TEST_OUT" | grep -q '"failed":0'; then
  echo "FAIL: pkg_no_io test: $TEST_OUT" >&2
  exit 1
fi
echo "pkg_no_io fmt/lint/test -> ok"

# 3. A dependent app without the switch builds and runs.
RUN_OUT=$("$PIONC" run "$APP")
[ "$RUN_OUT" = "pkg_no_io n=22 got=22" ] || { echo "FAIL: pkg_no_io run: '$RUN_OUT'" >&2; exit 1; }
echo "pkg_no_io run app -> $RUN_OUT"

# 4. `[render_thread]` alias gates the same; `enabled = false` turns it off.
sed 's/  let cell = fn(i : Int) -> Int { i \* 2 }/  let cell = fn(i : Int) -> Int { io_println("tick"); i * 2 }/' "$TMP_DIR/view.good" > "$UI/src/view.pion"
write_toml render_thread true
expect_violation "[render_thread] check"
write_toml no_io false
rc=0
OUT=$("$PIONC" check --json "$UI") || rc=$?
if printf '%s' "$OUT" | grep -q '"code":"E_NO_IO_VIOLATION"'; then
  echo "FAIL: pkg_no_io enabled = false still reports E_NO_IO_VIOLATION: $OUT" >&2
  exit 1
fi
echo "pkg_no_io [no_io] enabled = false -> rc=$rc, no E_NO_IO_VIOLATION"

echo "PASS: pkg_no_io"
