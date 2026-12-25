#!/bin/sh
set -eu

# Package-level `[no_io] enabled = true` (alias `[render_thread]`) E2E:
#   1. a real package with the switch fails `pionc check` with E_NO_IO_VIOLATION
#      at the exact on-disk line when a production source does IO;
#   2. the fixed package passes `check`, `fmt --check`, `lint` and `test` (its
#      `*_test.pion` files are not subject to the switch and may use `World`);
#      `lint --fix` never writes the injected suffix to disk; `check --server`
#      `files` overlays get the switch too;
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
  let n = render(View::{ width: 40 }, ch)
  debug_assert(n == 12, "render")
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

# 2b. `lint --fix` rewrites the on-disk file without the injected `#![no_io]`.
cat > "$UI/src/fixme.pion" <<'PION'
///|
pub fn scaled(x : Int) -> Int {
  let mut y = x * 3
  y
}
PION
FIX_OUT=$("$PIONC" lint --fix --json "$UI")
printf '%s' "$FIX_OUT" | grep -q '"fixed":1' || { echo "FAIL: pkg_no_io lint --fix expected fixed:1: $FIX_OUT" >&2; exit 1; }
grep -q '  let y = x \* 3' "$UI/src/fixme.pion" || { echo "FAIL: pkg_no_io lint --fix did not rewrite fixme.pion: $(cat "$UI/src/fixme.pion")" >&2; exit 1; }
if grep -q '#!\[' "$UI/src/fixme.pion" "$UI/src/view.pion"; then
  echo "FAIL: pkg_no_io lint --fix wrote the injected #![no_io] to disk" >&2
  exit 1
fi
[ "$(tail -c 2 "$UI/src/fixme.pion" | od -An -c | tr -d ' ')" = "}\n" ] || { echo "FAIL: pkg_no_io lint --fix changed the file tail" >&2; exit 1; }
cmp -s "$TMP_DIR/view.good" "$UI/src/view.pion" || { echo "FAIL: pkg_no_io lint --fix modified view.pion" >&2; exit 1; }
rm "$UI/src/fixme.pion"
echo "pkg_no_io lint --fix -> fixed 1, no injected suffix on disk"

# 2c. `check --server`: a `files` overlay of a production file gets the switch
#     (a violating overlay fails, the fixed one passes; tests stay exempt).
python3 -S - "$PIONC" "$UI" "$TMP_DIR/view.good" <<'PY'
import json, subprocess, sys
pionc, ui, good_path = sys.argv[1], sys.argv[2], sys.argv[3]
good = open(good_path).read()
bad = good.replace("let cell = fn(i : Int) -> Int { i * 2 }", 'let cell = fn(i : Int) -> Int { io_println("tick"); i * 2 }')
assert bad != good
p = subprocess.Popen([pionc, "check", "--server", ui], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
def rpc(req):
    p.stdin.write(json.dumps(req) + "\n")
    p.stdin.flush()
    line = p.stdout.readline()
    assert line, "server exited: " + p.stderr.read()
    return json.loads(line)
def codes(r):
    return [d["code"] for d in r.get("diagnostics", [])]
r0 = rpc({"id": 1})
assert r0["ok"] is True, r0
r1 = rpc({"id": 2, "files": {"src/view.pion": bad}})
assert r1["ok"] is False and "E_NO_IO_VIOLATION" in codes(r1), r1
assert any(d["code"] == "E_NO_IO_VIOLATION" and d["line"] == 8 for d in r1["diagnostics"]), r1
r2 = rpc({"id": 3, "files": {"src/view.pion": good}})
assert r2["ok"] is True, r2
r3 = rpc({"id": 4, "full_replace": True, "files": {"src/view.pion": bad}})
assert r3["ok"] is False and "E_NO_IO_VIOLATION" in codes(r3), r3
r4 = rpc({"id": 5, "full_replace": True, "files": {"src/view.pion": good}})
assert r4["ok"] is True, r4
p.stdin.close()
p.wait(timeout=30)
print("pkg_no_io check --server -> overlay violation rejected, fixed overlay ok (incl. full_replace)")
PY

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
