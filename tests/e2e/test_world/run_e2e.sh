#!/bin/sh
# `test "name" (w : World)` / `bench "name" (w : World)` and `[test] build_bin`
# (SPEC.md §3.2, §5.3, §6):
#   (a) one package mixing World and World-free tests runs natively (dev and
#       --release) and on Wasm32 (dev and --release, when `node` exists), under
#       batching, --jobs 1, --filter, --isolate and --no-run -o; the World
#       tests reach io_println / clock_now_ms on both targets;
#   (b) a World bench runs under `pionc bench`;
#   (c) E_TEST_PARAMS (with a "maybe" edit, no cascade); `#no_io` (file
#       attribute, `[no_io]` package switch, item attribute) over whole test /
#       bench blocks: World parameter, World IO builtins, World closures;
#   (d) every test process gets its own package's PION_TEST_PKG_DIR and
#       PION_TEST_BIN (only with `[test] build_bin = true`, never a caller's)
#       and stdin on the null device, alone or in a workspace, with --jobs 4,
#       --jobs 1, --isolate and on Wasm32; `--no-run` reports that
#       environment; `[test] build_bin`: `--json` lists `test_bins`, editing
#       `main` rebuilds the binary, --release tests the release binary,
#       PION_TEST_BIN_<name> reaches other packages, `fn main` is found by
#       parsing, a package without one is E_TEST_BUILD_BIN_NO_MAIN, bad
#       `[test]` keys / values and `[test]` in a virtual root are errors;
#       several `--deps` roots sharing a declaring package build and test it
#       once, and every test process still gets its own environment (two
#       packages sharing a name across roots included);
#   (e) std/cmdtest snapshots: a mismatch fails `pionc test` with a line
#       diff; PION_UPDATE_SNAPSHOTS=1 rewrites the file (redactions applied);
#   (f) a `[verify]` package with a World test extracts to Lean unchanged.
set -eu
. "$(dirname -- "$0")/../lib.sh"

PIONC="${1:?usage: run_e2e.sh <pionc-bin>}"
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

fail() {
  echo "FAIL: test_world e2e: $1" >&2
  exit 1
}
has() {
  case "$1" in *"$2"*) return 0 ;; esac
  return 1
}

world_cases() {
cd "$TMP_DIR"
# ---------------------------------------------------------------------------
# (a) mixed World / World-free tests
# ---------------------------------------------------------------------------
mkdir mixed
printf '[package]\nname = "mixed"\n' > mixed/pion.toml
cat > mixed/lib.pion <<'PION'
pub fn add(a : Int, b : Int) -> Int {
  a + b
}

bench "add_world" (w : World) {
  let t0 = clock_now_ms(w)
  bench_loop {
    black_box(add(1, 2))
  }
  debug_assert(t0 > 0L)
}
PION
cat > mixed/lib_test.pion <<'PION'
test "pure_a" {
  debug_assert(add(1, 2) == 3)
}

test "io" (w : World) {
  let t0 = clock_now_ms(w)
  let t1 = clock_now_ms(w)
  debug_assert(t0 >= 0L && t1 >= t0)
  io_println(w, "world-test-io-ok")
}

test "pure_b" {
  debug_assert(add(2, 2) == 4)
}

test "io_unused" (_w : World) {
  debug_assert(add(0, 0) == 0)
}
PION
for MODE in "" "--release"; do
  for J in "" "--jobs 1"; do
    # shellcheck disable=SC2086
    OUT="$("$PIONC" test $MODE $J mixed)" || fail "native $MODE $J: $OUT"
    has "$OUT" "world-test-io-ok" || fail "native $MODE $J: io_println missing: $OUT"
    has "$OUT" "4 passed; 0 failed" || fail "native $MODE $J: $OUT"
  done
done
OUT="$("$PIONC" test --filter io mixed)"
has "$OUT" "2 passed; 0 failed" || fail "--filter io: $OUT"
OUT="$("$PIONC" test --isolate mixed)"
has "$OUT" "world-test-io-ok" && has "$OUT" "4 passed; 0 failed" || fail "--isolate: $OUT"
JSON="$("$PIONC" test --json mixed)"
has "$JSON" '"passed":4,"failed":0' || fail "--json: $JSON"
has "$JSON" '"test_bins"' && fail "test_bins without [test] build_bin: $JSON"
EXE="$TMP_DIR/mixed_tests"
"$PIONC" test --no-run -o "$EXE" mixed >/dev/null
[ -x "$EXE" ] || [ -x "$EXE.exe" ] || fail "--no-run -o wrote no binary"
[ -x "$EXE" ] || EXE="$EXE.exe"
# Test index 1 is `io`: runs standalone with its own World.
OUT="$("$EXE" 1 | tr -d '\r')"
[ "$OUT" = "world-test-io-ok" ] || fail "--no-run -o binary idx 1: $OUT"
"$EXE" 0 >/dev/null || fail "--no-run -o binary idx 0"
if command -v node >/dev/null 2>&1; then
  for MODE in "" "--release"; do
    # shellcheck disable=SC2086
    OUT="$("$PIONC" test --target wasm32 $MODE mixed)" || fail "wasm32 $MODE: $OUT"
    has "$OUT" "world-test-io-ok" && has "$OUT" "4 passed; 0 failed" || fail "wasm32 $MODE: $OUT"
  done
  OUT="$("$PIONC" test --target wasm32 --isolate --filter io mixed)"
  has "$OUT" "world-test-io-ok" && has "$OUT" "2 passed; 0 failed" || fail "wasm32 --isolate: $OUT"
else
  echo "test_world e2e: SKIP wasm32 (no node on PATH)"
fi

# ---------------------------------------------------------------------------
# (b) World bench
# ---------------------------------------------------------------------------
OUT="$("$PIONC" bench --iters 1 --samples 1 --json mixed)" || fail "bench: $OUT"
has "$OUT" '"add_world"' || fail "bench output: $OUT"

# ---------------------------------------------------------------------------
# (c) diagnostics
# ---------------------------------------------------------------------------
mkdir badp
printf '[package]\nname = "badp"\n' > badp/pion.toml
printf 'pub fn f() -> Int {\n  1\n}\n' > badp/lib.pion
printf 'test "two" (w : World, n : Int) {\n  debug_assert(f() == 1)\n}\n' > badp/lib_test.pion
JSON="$("$PIONC" test --json badp || true)"
has "$JSON" '"code":"E_TEST_PARAMS"' || fail "E_TEST_PARAMS: $JSON"
has "$JSON" '"replacement":"(w : World) "' || fail "E_TEST_PARAMS edit: $JSON"
printf 'test "typed" (w : Int) {\n  debug_assert(f() == 1)\n}\n' > badp/lib_test.pion
JSON="$("$PIONC" test --json badp || true)"
has "$JSON" '"code":"E_TEST_PARAMS"' || fail "E_TEST_PARAMS non-World: $JSON"
printf 'test "mut" (mut w : World) {\n  io_println(w, "a")\n}\n' > badp/lib_test.pion
JSON="$("$PIONC" test --json badp || true)"
has "$JSON" '"code":"E_TEST_PARAMS"' || fail "E_TEST_PARAMS mut: $JSON"
has "$JSON" 'undefined identifier' && fail "E_TEST_PARAMS cascade: $JSON"
has "$JSON" 'E_CAPABILITY_MISSING' && fail "E_TEST_PARAMS capability cascade: $JSON"
printf '#![no_io]\ntest "noio" (w : World) {\n  io_println(w, "x")\n}\n' > badp/lib_test.pion
JSON="$("$PIONC" test --json badp || true)"
has "$JSON" '"code":"E_NO_IO_VIOLATION"' || fail "#![no_io] World test: $JSON"
has "$JSON" 'undefined identifier' && fail "#![no_io] cascade: $JSON"
# `#no_io` covers whole test / bench blocks: file attribute, package switch
# and item attribute; World parameter, World-less IO builtins in the body and
# World-taking closures are all E_NO_IO_VIOLATION. `[no_io]` covers production
# sources only, so a `*_test.pion` World test stays allowed.
noio_case() { # $1 label, $2 file name, $3 source, $4 expected code or "ok"
  rm -rf noio && mkdir noio
  printf '[package]\nname = "noio"\n' > noio/pion.toml
  if [ "${5:-}" = pkg ]; then printf '\n[no_io]\nenabled = true\n' >> noio/pion.toml; fi
  printf 'pub fn f() -> Int {\n  1\n}\n' > noio/lib.pion
  printf '%b' "$3" > "noio/$2"
  J="$("$PIONC" test --json noio || true)"
  if [ "$4" = ok ]; then
    has "$J" '"ok":true' || fail "no_io $1: expected ok: $J"
  else
    has "$J" "\"code\":\"$4\"" || fail "no_io $1: expected $4: $J"
    has "$J" 'undefined identifier' && fail "no_io $1: cascade: $J"
  fi
  return 0
}
MMAP='  match fs_mmap_ro("/nonexistent") {\n    Ok(_) => ()\n    Err(_) => ()\n  }\n'
noio_case "file, World param" lib_test.pion '#![no_io]\ntest "t" (w : World) {\n  io_println(w, "x")\n}\n' E_NO_IO_VIOLATION
noio_case "file, IO builtin in body" lib_test.pion "#![no_io]\ntest \"t\" {\n$MMAP}\n" E_NO_IO_VIOLATION
noio_case "file, World closure in body" lib_test.pion '#![no_io]\ntest "t" {\n  let g = fn(w : World) -> Unit { io_println(w, "x") }\n  let _ = g\n}\n' E_NO_IO_VIOLATION
noio_case "file, bench IO builtin" bench.pion "#![no_io]\nbench \"b\" {\n$MMAP}\n" E_NO_IO_VIOLATION
noio_case "file, pure test" lib_test.pion '#![no_io]\ntest "t" {\n  debug_assert(f() == 1)\n}\n' ok
noio_case "item attribute, World param" lib_test.pion '#no_io\ntest "t" (w : World) {\n  io_println(w, "x")\n}\n' E_NO_IO_VIOLATION
noio_case "item attribute, IO builtin" lib_test.pion "#no_io\ntest \"t\" {\n$MMAP}\n" E_NO_IO_VIOLATION
noio_case "package, inline test in production source" inline.pion "test \"t\" {\n$MMAP}\n" E_NO_IO_VIOLATION pkg
noio_case "package, World test in *_test.pion" lib_test.pion 'test "t" (w : World) {\n  io_println(w, "x")\n}\n' ok pkg

snapshot_cases
}

build_bin_cases() {
cd "$TMP_DIR"
# ---------------------------------------------------------------------------
# (d) [test] build_bin
# ---------------------------------------------------------------------------
mkdir -p ws/cli_a ws/cli_b ws/plain
printf '[workspace]\nmembers = ["cli_a", "cli_b", "plain"]\n' > ws/pion.toml
for P in cli_a cli_b; do
  printf '[package]\nname = "%s"\n\n[test]\nbuild_bin = true\n' "$P" > "ws/$P/pion.toml"
  cat > "ws/$P/main.pion" <<PION
pub fn main(w : World) -> Int {
  let a = world_args(w)
  if a.length() > 1 && a[1] == "--help" {
    io_println(w, "usage: $P v1")
    return 0
  }
  let mut dev = false
  debug_assert({
    dev = true
    true
  })
  io_println(w, if dev { "dev" } else { "release" })
  if a.length() > 1 { 2 } else { 0 }
}
PION
  cat > "ws/$P/main_test.pion" <<PION
fn bin_of(w : World, key : String) -> String {
  match env_get(w, key) {
    Some(v) => v
    None => panic(key + " unset")
  }
}

test "own binary" (w : World) {
  let b = bin_of(w, "PION_TEST_BIN_$P")
  match proc_exec_capture(w, [b, "--help"]) {
    Ok(o) => io_println(w, "$P help=" + o.trim())
    Err(e) => panic(e)
  }
  match proc_exec_capture(w, [b]) {
    Ok(o) => io_println(w, "$P mode=" + o.trim())
    Err(e) => panic(e)
  }
  match proc_exec_capture(w, [b, "nope"]) {
    Ok(_) => panic("unknown subcommand exited 0")
    Err(e) => debug_assert(e.starts_with("exit 2"), e)
  }
  io_println(w, "$P dir=" + bin_of(w, "PION_TEST_PKG_DIR_$P"))
  // Unsuffixed variables are this package's own, however the run is made.
  io_println(w, "$P own=" + (if bin_of(w, "PION_TEST_BIN") == b { "yes" } else { "NO" }))
  let pd = bin_of(w, "PION_TEST_PKG_DIR")
  io_println(w, "$P pkgdir=" + (if pd.ends_with("$P") && pd == bin_of(w, "PION_TEST_PKG_DIR_$P") { "ok" } else { pd }))
}

test "stdin is the null device" (w : World) {
  match io_read_line(w) {
    Some(l) => panic("stdin delivered a line: " + l)
    None => io_println(w, "$P stdin=eof")
  }
}
PION
done
printf '[package]\nname = "plain"\n' > ws/plain/pion.toml
printf 'pub fn g() -> Int {\n  1\n}\n' > ws/plain/lib.pion
cat > ws/plain/lib_test.pion <<'PION'
test "env of a package without build_bin" (w : World) {
  match env_get(w, "PION_TEST_BIN") {
    Some(v) => io_println(w, "plain sees=" + v)
    None => io_println(w, "plain sees=<unset>")
  }
  match env_get(w, "PION_TEST_PKG_DIR") {
    Some(v) => io_println(w, "plain pkgdir=" + (if v.ends_with("plain") { "ok" } else { v }))
    None => io_println(w, "plain pkgdir=<unset>")
  }
  match io_read_line(w) {
    Some(l) => panic("stdin delivered a line: " + l)
    None => io_println(w, "plain stdin=eof")
  }
}
PION
# One declaring package: PION_TEST_BIN is its binary.
OUT="$("$PIONC" test ws/cli_a)" || fail "cli_a: $OUT"
has "$OUT" "cli_a help=usage: cli_a v1" || fail "cli_a --help: $OUT"
has "$OUT" "cli_a mode=dev" || fail "cli_a dev binary: $OUT"
has "$OUT" "cli_a own=yes" && has "$OUT" "cli_a pkgdir=ok" || fail "cli_a PION_TEST_BIN / PION_TEST_PKG_DIR: $OUT"
has "$OUT" "cli_a stdin=eof" || fail "cli_a stdin: $OUT"
OUT="$("$PIONC" test --release ws/cli_a)" || fail "cli_a --release: $OUT"
has "$OUT" "cli_a mode=release" || fail "cli_a release binary: $OUT"
JSON="$("$PIONC" test --json ws/cli_a)"
has "$JSON" '"test_bins":[{"package":"cli_a","env":"PION_TEST_BIN_cli_a","path":"' || fail "test_bins: $JSON"
JSON="$("$PIONC" test --no-run --json ws/cli_a)"
has "$JSON" '"no_run":true' && has "$JSON" '"test_bins":[{"package":"cli_a"' || fail "--no-run test_bins: $JSON"
# Editing main rebuilds the binary the tests see.
sed 's/usage: cli_a v1/usage: cli_a v2/' ws/cli_a/main.pion > ws/cli_a/main.tmp && mv ws/cli_a/main.tmp ws/cli_a/main.pion
OUT="$("$PIONC" test ws/cli_a)" || fail "cli_a v2: $OUT"
has "$OUT" "cli_a help=usage: cli_a v2" || fail "stale binary after editing main: $OUT"
# Whole workspace, in parallel and serially: both declaring packages see their
# own PION_TEST_BIN / PION_TEST_PKG_DIR; a package without build_bin sees no
# PION_TEST_BIN (not even the caller's) and its own PION_TEST_PKG_DIR; stdin
# is the null device everywhere (batched and --isolate).
for MODE in "--jobs 4" "--jobs 1" "--isolate"; do
  # shellcheck disable=SC2086
  OUT="$(printf 'not for tests\n' | PION_TEST_BIN=outer "$PIONC" test $MODE ws)" || fail "workspace $MODE: $OUT"
  for P in cli_a cli_b; do
    has "$OUT" "$P own=yes" && has "$OUT" "$P pkgdir=ok" && has "$OUT" "$P stdin=eof" || fail "workspace $MODE $P env: $OUT"
  done
  has "$OUT" "cli_b help=usage: cli_b v1" || fail "cli_b own binary: $OUT"
  has "$OUT" "cli_a dir=" && has "$OUT" "ws/cli_a" || fail "PION_TEST_PKG_DIR_cli_a: $OUT"
  has "$OUT" "plain sees=<unset>" && has "$OUT" "plain pkgdir=ok" && has "$OUT" "plain stdin=eof" || fail "plain package env $MODE: $OUT"
done
JSON="$(PION_TEST_BIN=outer "$PIONC" test --json ws)"
has "$JSON" '"failed":0' || fail "workspace --json: $JSON"
# --no-run states the environment each binary needs.
JSON="$("$PIONC" test --no-run --json ws/plain)"
has "$JSON" '"env":{"PION_TEST_PKG_DIR":"' || fail "--no-run env: $JSON"
OUT="$("$PIONC" test --no-run ws/cli_a)"
has "$OUT" "env: PION_TEST_PKG_DIR=" && has "$OUT" "PION_TEST_BIN=" || fail "--no-run env text: $OUT"
if command -v node >/dev/null 2>&1; then
  OUT="$(printf 'not for tests\n' | "$PIONC" test --target wasm32 ws/plain)" || fail "wasm32 env: $OUT"
  has "$OUT" "plain pkgdir=ok" && has "$OUT" "plain stdin=eof" || fail "wasm32 env: $OUT"
  OUT="$(printf 'not for tests\n' | "$PIONC" test --target wasm32 --isolate ws/plain)" || fail "wasm32 --isolate env: $OUT"
  has "$OUT" "plain pkgdir=ok" && has "$OUT" "plain stdin=eof" || fail "wasm32 --isolate env: $OUT"
fi
# Several `--deps` roots sharing a declaring package (sibling roots, no
# enclosing workspace): r1 and r2 both depend on `shared`; `tool` is a third
# root that nobody depends on. `shared` is built and tested once; every test
# process, batched in parallel or serially, sees its own PION_TEST_BIN /
# PION_TEST_PKG_DIR; PION_TEST_BIN_tool reaches packages that do not depend
# on `tool` (it is a standalone `pionc build` of its directory, the same
# whichever root reached it).
mkdir -p mr/r1 mr/r2 mr/shared mr/tool
for P in r1 r2 shared tool; do
  {
    printf '[package]\nname = "%s"\n' "$P"
    case "$P" in r1|r2) printf '\n[dependencies]\nshared = { path = "../shared" }\n' ;; esac
    printf '\n[test]\nbuild_bin = true\n'
  } > "mr/$P/pion.toml"
  printf 'pub fn main(w : World) -> Int {\n  io_println(w, "i am %s")\n  0\n}\n' "$P" > "mr/$P/main.pion"
  cat > "mr/$P/main_test.pion" <<PION
fn var(w : World, key : String) -> String {
  match env_get(w, key) {
    Some(v) => v
    None => panic(key + " unset")
  }
}

fn run(w : World, bin : String) -> String {
  match proc_exec_capture(w, [bin]) {
    Ok(o) => o.trim()
    Err(e) => panic(e)
  }
}

test "$P env" (w : World) {
  debug_assert(run(w, var(w, "PION_TEST_BIN")) == "i am $P", "$P: own binary")
  debug_assert(var(w, "PION_TEST_BIN") == var(w, "PION_TEST_BIN_$P"), "$P: suffixed binary")
  let d = var(w, "PION_TEST_PKG_DIR")
  debug_assert(d.ends_with("$P") && d == var(w, "PION_TEST_PKG_DIR_$P"), "$P: package dir " + d)
  debug_assert(run(w, var(w, "PION_TEST_BIN_tool")) == "i am tool", "$P: tool binary")
  io_println(w, "$P env ok")
}
PION
done
for MODE in "--jobs 4" "--jobs 1" "--isolate"; do
  # shellcheck disable=SC2086
  OUT="$("$PIONC" test --deps $MODE mr/r1 mr/r2 mr/tool)" || fail "multi-root $MODE: $OUT"
  for P in r1 r2 shared tool; do
    [ "$(printf '%s\n' "$OUT" | grep -c "^$P env ok")" = 1 ] || fail "multi-root $MODE: $P ran other than once: $OUT"
  done
done
"$PIONC" test --deps --json mr/r1 mr/r2 mr/tool > mr.json || fail "multi-root --json: $(cat mr.json)"
"$PIONC" test --deps --no-run --json mr/r1 mr/r2 mr/tool > mr_norun.json || fail "multi-root --no-run --json: $(cat mr_norun.json)"
python3 - mr.json mr_norun.json <<'PY' || fail "multi-root test_bins / tests"
import json, sys
d = json.load(open(sys.argv[1]))
assert d["ok"] and d["failed"] == 0, d
assert sorted(t["pkg"] for t in d["tests"]) == ["r1", "r2", "shared", "tool"], d["tests"]
for f in sys.argv[1:]:
    bins = json.load(open(f))["test_bins"]
    assert sorted(b["package"] for b in bins) == ["r1", "r2", "shared", "tool"], (f, bins)
    assert len({b["path"] for b in bins}) == 4, (f, bins)
PY
# Two different packages sharing a name across roots (mr2/a/x and mr2/b/x):
# each test process gets its own package's PION_TEST_PKG_DIR (the environment
# is keyed by package directory, not by name), natively and on Wasm32.
mkdir -p mr2/a/r mr2/a/x mr2/b/r mr2/b/x
for S in a b; do
  printf '[package]\nname = "x"\n' > "mr2/$S/x/pion.toml"
  printf '%s' "$S" > "mr2/$S/x/which"
  printf 'pub fn v() -> Int {\n  1\n}\n' > "mr2/$S/x/lib.pion"
  cat > "mr2/$S/x/lib_test.pion" <<'PION'
test "x pkg dir" (w : World) {
  match env_get(w, "PION_TEST_PKG_DIR") {
    Some(d) =>
    match fs_read_if_exists(w, d + "/which") {
      Ok(Some(t)) => io_println(w, "x saw " + t)
      _ => panic("no marker in " + d)
    }
    None => panic("PION_TEST_PKG_DIR unset")
  }
}
PION
  printf '[package]\nname = "r%s"\n\n[dependencies]\nx = { path = "../x" }\n' "$S" > "mr2/$S/r/pion.toml"
  printf 'test "r" {\n  debug_assert(true)\n}\n' > "mr2/$S/r/lib_test.pion"
done
for MODE in "--jobs 4" "--jobs 1" "--isolate" "--target wasm32"; do
  case "$MODE" in *wasm32*) command -v node >/dev/null 2>&1 || continue ;; esac
  # shellcheck disable=SC2086
  OUT="$("$PIONC" test --deps $MODE mr2/a/r mr2/b/r)" || fail "same-name roots $MODE: $OUT"
  [ "$(printf '%s\n' "$OUT" | grep -c '^x saw a$')" = 1 ] && [ "$(printf '%s\n' "$OUT" | grep -c '^x saw b$')" = 1 ] \
    || fail "same-name roots $MODE: each x must see its own directory: $OUT"
done
# `fn main` is found by parsing, whatever its layout or attributes.
mkdir spaced
printf '[package]\nname = "spaced"\n\n[test]\nbuild_bin = true\n' > spaced/pion.toml
printf '#no_io\npub fn helper() -> Int {\n  1\n}\n\npub fn main (w : World) -> Int {\n  io_println(w, "spaced")\n  helper() - 1\n}\n' > spaced/main.pion
printf 'test "t" (w : World) {\n  debug_assert(env_get(w, "PION_TEST_BIN") is Some(_))\n}\n' > spaced/main_test.pion
OUT="$("$PIONC" test spaced)" || fail "main with a space before ( : $OUT"
# No main.
mkdir nomain
printf '[package]\nname = "nomain"\n\n[test]\nbuild_bin = true\n' > nomain/pion.toml
printf 'pub fn h() -> Int {\n  1\n}\n' > nomain/lib.pion
printf 'test "t" {\n  debug_assert(h() == 1)\n}\n' > nomain/lib_test.pion
JSON="$("$PIONC" test --json nomain || true)"
has "$JSON" 'E_TEST_BUILD_BIN_NO_MAIN' || fail "no main: $JSON"
# Manifest validation.
printf '[package]\nname = "nomain"\n\n[test]\nbuild_bin = "yes"\n' > nomain/pion.toml
OUT="$("$PIONC" test nomain 2>&1 || true)"
has "$OUT" '`build_bin` in [test] must be `true` or `false`' || fail "bad build_bin value: $OUT"
mkdir vroot
printf '[workspace]\nmembers = []\n\n[test]\nbuild_bin = true\n' > vroot/pion.toml
OUT="$("$PIONC" test vroot 2>&1 || true)"
has "$OUT" '`[test]` in a virtual workspace root' || fail "[test] in a virtual root: $OUT"
printf '[package]\nname = "nomain"\n\n[test]\nbuild_bins = true\n' > nomain/pion.toml
OUT="$("$PIONC" test nomain 2>&1 || true)"
has "$OUT" 'unknown key `build_bins` in [test]' || fail "unknown [test] key: $OUT"

}

snapshot_cases() {
# ---------------------------------------------------------------------------
# (e) std/cmdtest snapshots through pionc test
# ---------------------------------------------------------------------------
mkdir -p snap/snapshots
cat > snap/pion.toml <<TOML
[package]
name = "snap"

[dev-dependencies]
cmdtest = { std = true }

[test]
build_bin = true
TOML
cat > snap/main.pion <<'PION'
pub fn main(w : World) -> Int {
  io_println(w, "line one")
  io_println(w, "took " + (clock_now_ms(w) % 1000L + 1000L).to_string() + " ms")
  0
}
PION
cat > snap/main_test.pion <<'PION'
import "cmdtest"

test "snap" (w : World) {
  let o = cmdtest::bin(w).output(w).assert_success()
  cmdtest::assert_snapshot(w, "run", o.stdout_text(), [cmdtest::Redaction::Pattern("[0-9]+ ms", "[n] ms")])
}
PION
printf 'line ONE\ntook [n] ms\n' > snap/snapshots/run.snap
OUT="$("$PIONC" test snap 2>&1 || true)"
has "$OUT" "snapshot" && has "$OUT" "differs" || fail "snapshot mismatch not reported: $OUT"
has "$OUT" "-line ONE" && has "$OUT" "+line one" || fail "snapshot diff: $OUT"
has "$OUT" "0 passed; 1 failed" || fail "snapshot mismatch did not fail: $OUT"
PION_UPDATE_SNAPSHOTS=1 "$PIONC" test snap >/dev/null || fail "update mode"
[ "$(cat snap/snapshots/run.snap)" = "$(printf 'line one\ntook [n] ms')" ] || fail "updated snapshot: $(cat snap/snapshots/run.snap)"
OUT="$("$PIONC" test snap)" || fail "snapshot after update: $OUT"

# ---------------------------------------------------------------------------
# (f) a `[verify]` package with World tests still extracts to Lean (tests are
#     never `#verify`, never extracted) and its tests run.
# ---------------------------------------------------------------------------
mkdir vpkg
printf '[package]\nname = "vpkg"\n\n[verify]\nenabled = true\n' > vpkg/pion.toml
printf 'pub fn inc(x : Int) -> Int {\n  x + 1\n}\n\ntest "inline" (w : World) {\n  io_println(w, "inline=" + inc(1).to_string())\n}\n' > vpkg/lib.pion
JSON="$("$PIONC" extract-lean --json --out "$TMP_DIR/vpkg_lean" vpkg)" || fail "extract-lean: $JSON"
has "$JSON" '"funs":1' || fail "extract-lean funs: $JSON"
OUT="$("$PIONC" test vpkg)" || fail "[verify] World test: $OUT"
has "$OUT" "inline=2" || fail "[verify] World test output: $OUT"

}

e2e_pair world_cases build_bin_cases
echo "[PASS] test_world e2e (World tests native+wasm32 dev/release, batch/--jobs 1/--filter/--isolate/--no-run -o, World bench, E_TEST_PARAMS + no_io, [test] build_bin env/json/rebuild/release/workspace/no-main/manifest, cmdtest snapshots diff + update, [verify] + World test extract-lean)"
