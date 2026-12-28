#!/bin/sh
# End-to-end test for W2-2 external dependency native code gate:
# external (git/registry) dependencies declaring [link*] / [link.dep.*] /
# [link.test*] (in test/lint/fetch/add loads) or `extern "C" fn` are denied
# by default with E_EXTERNAL_NATIVE_DENIED unless explicitly listed by exact
# canonical [package].name in root pion.toml `[native] allow_deps`.
# usage: sh tests/e2e/external_native_gate/run_e2e.sh <pionc>
set -eu
PIONC=$(CDPATH= cd -- "$(dirname -- "$1")" && pwd)/$(basename -- "$1")
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
export PION_QBE="${PION_QBE:-$ROOT_DIR/out/qbe}"
export PION_RT_LIB="${PION_RT_LIB:-$ROOT_DIR/out/libpionrt.a}"
export PION_REGISTRY=off
export PION_SRC="${PION_SRC:-$ROOT_DIR}"

W=$(mktemp -d)
cleanup() {
  chmod -R u+w "$W" 2>/dev/null || true
  rm -rf "$W"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

export PION_CACHE_DIR="$W/cache"
mkdir -p "$PION_CACHE_DIR"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

expect_has() {
  hay="$1"
  needle="$2"
  label="$3"
  case "$hay" in
    *"$needle"*) ;;
    *) fail "$label: expected substring [$needle], got: $hay" ;;
  esac
}

expect_not_has() {
  hay="$1"
  needle="$2"
  label="$3"
  case "$hay" in
    *"$needle"*) fail "$label: unexpected substring [$needle] in: $hay" ;;
    *) ;;
  esac
}

run_fail() {
  set +e
  OUT=$("$@" 2>&1)
  RC=$?
  set -e
  if [ "$RC" -eq 0 ]; then
    fail "expected failure for: $*; output=$OUT"
  fi
  printf '%s' "$OUT"
}

git_init_commit() {
  dir="$1"
  git -C "$dir" init -q
  git -C "$dir" config user.email "ci@example.com"
  git -C "$dir" config user.name "CI"
  git -C "$dir" add -A
  git -C "$dir" commit -q -m "init"
}

# ---------------------------------------------------------------------------
# Fixture git repositories
# ---------------------------------------------------------------------------
# 1. ext_c: git dep with [link] c_sources + extern "C" fn + self-allow attempt
mkdir -p "$W/ext_c/src" "$W/ext_c/csrc"
cat > "$W/ext_c/pion.toml" <<'TOML'
[package]
name = "ext_c"
version = "0.1.0"

[link]
c_sources = ["csrc/ext_c.c"]

[native]
allow_deps = ["ext_c"]
TOML
cat > "$W/ext_c/csrc/ext_c.c" <<'EOF'
#include <stdint.h>
int64_t ext_c_val(void) { return 40; }
EOF
cat > "$W/ext_c/src/lib.pion" <<'PION'
extern "C" fn ext_c_val() -> Int64
pub fn value() -> Int64 { unsafe { ext_c_val() } }
PION
git_init_commit "$W/ext_c"
EXT_C_REV=$(git -C "$W/ext_c" rev-parse HEAD)

# 2. ext_libs: git dep with only [link] libs (no c_sources)
mkdir -p "$W/ext_libs/src"
cat > "$W/ext_libs/pion.toml" <<'TOML'
[package]
name = "ext_libs"
version = "0.1.0"

[link]
libs = ["m"]
TOML
cat > "$W/ext_libs/src/lib.pion" <<'PION'
pub fn value() -> Int64 { 2L }
PION
git_init_commit "$W/ext_libs"
EXT_LIBS_REV=$(git -C "$W/ext_libs" rev-parse HEAD)

# 3. ext_only: git dep with NO [link], only extern "C" fn (libc abs)
mkdir -p "$W/ext_only/src"
cat > "$W/ext_only/pion.toml" <<'TOML'
[package]
name = "ext_only"
version = "0.1.0"
TOML
cat > "$W/ext_only/src/lib.pion" <<'PION'
extern "C" fn c_abs(x : Int) -> Int = "abs"
pub fn pos(x : Int) -> Int { unsafe { c_abs(x) } }
PION
git_init_commit "$W/ext_only"
EXT_ONLY_REV=$(git -C "$W/ext_only" rev-parse HEAD)

# 4. ext_pure: pure-Pion git dep mentioning extern "C" only in comment/string
mkdir -p "$W/ext_pure/src"
cat > "$W/ext_pure/pion.toml" <<'TOML'
[package]
name = "ext_pure"
version = "0.1.0"
TOML
cat > "$W/ext_pure/src/lib.pion" <<'PION'
// extern "C" fn fake_comment() -> Int
pub fn note() -> String { "extern \"C\" fn fake_str() -> Int" }
pub fn ok_val() -> Int { 7 }
PION
git_init_commit "$W/ext_pure"
EXT_PURE_REV=$(git -C "$W/ext_pure" rev-parse HEAD)

# 5. ext_mid: transitive git dep pulling ext_c and attempting to authorize it
mkdir -p "$W/ext_mid/src"
cat > "$W/ext_mid/pion.toml" <<TOML
[package]
name = "ext_mid"
version = "0.1.0"

[dependencies]
ext_c = { git = "file://$W/ext_c", rev = "$EXT_C_REV" }

[native]
allow_deps = ["ext_c"]
TOML
cat > "$W/ext_mid/src/lib.pion" <<'PION'
import "ext_c"
pub fn value() -> Int64 { ext_c::value() + 1L }
PION
git_init_commit "$W/ext_mid"
EXT_MID_REV=$(git -C "$W/ext_mid" rev-parse HEAD)

# 6. ext_mono: monorepo git dep where top pkg uses a relative path subpkg with [link]
mkdir -p "$W/ext_mono/top/src" "$W/ext_mono/sub/src" "$W/ext_mono/sub/csrc"
cat > "$W/ext_mono/top/pion.toml" <<'TOML'
[package]
name = "ext_top"
version = "0.1.0"

[dependencies]
ext_sub = { path = "../sub" }
TOML
cat > "$W/ext_mono/top/src/lib.pion" <<'PION'
import "ext_sub"
pub fn value() -> Int64 { ext_sub::value() }
PION
cat > "$W/ext_mono/sub/pion.toml" <<'TOML'
[package]
name = "ext_sub"
version = "0.1.0"

[link]
c_sources = ["csrc/sub.c"]
TOML
cat > "$W/ext_mono/sub/csrc/sub.c" <<'EOF'
#include <stdint.h>
int64_t ext_sub_val(void) { return 9; }
EOF
cat > "$W/ext_mono/sub/src/lib.pion" <<'PION'
extern "C" fn ext_sub_val() -> Int64
pub fn value() -> Int64 { unsafe { ext_sub_val() } }
PION
git_init_commit "$W/ext_mono"
EXT_MONO_REV=$(git -C "$W/ext_mono" rev-parse HEAD)

# 7. ext_link_test: git dep with only [link.test] libs
mkdir -p "$W/ext_link_test/src"
cat > "$W/ext_link_test/pion.toml" <<'TOML'
[package]
name = "ext_link_test"
version = "0.1.0"

[link.test]
libs = ["m"]
TOML
cat > "$W/ext_link_test/src/lib.pion" <<'PION'
pub fn value() -> Int { 5 }
PION
git_init_commit "$W/ext_link_test"
EXT_LT_REV=$(git -C "$W/ext_link_test" rev-parse HEAD)

# 8. ext_upd: git dep that starts pure and later adds extern "C"
mkdir -p "$W/ext_upd/src"
cat > "$W/ext_upd/pion.toml" <<'TOML'
[package]
name = "ext_upd"
version = "0.1.0"
TOML
cat > "$W/ext_upd/src/lib.pion" <<'PION'
pub fn value() -> Int { 1 }
PION
git_init_commit "$W/ext_upd"
EXT_UPD_V1=$(git -C "$W/ext_upd" rev-parse HEAD)
cat > "$W/ext_upd/src/lib.pion" <<'PION'
extern "C" fn c_abs(x : Int) -> Int = "abs"
pub fn value() -> Int { unsafe { c_abs(-1) } }
PION
git -C "$W/ext_upd" add -A
git -C "$W/ext_upd" commit -q -m "add extern"
EXT_UPD_V2=$(git -C "$W/ext_upd" rev-parse HEAD)

# 9. Local non-external path dep with [link] c_sources + extern "C"
mkdir -p "$W/local_native/src" "$W/local_native/csrc"
cat > "$W/local_native/pion.toml" <<'TOML'
[package]
name = "local_native"
version = "0.1.0"

[link]
c_sources = ["csrc/ln.c"]
TOML
cat > "$W/local_native/csrc/ln.c" <<'EOF'
#include <stdint.h>
int64_t ln_val(void) { return 1; }
EOF
cat > "$W/local_native/src/lib.pion" <<'PION'
extern "C" fn ln_val() -> Int64
pub fn value() -> Int64 { unsafe { ln_val() } }
PION

# ---------------------------------------------------------------------------
# Case 1: pure external dep + comment/string "extern C" + std/* + local path dep
# ---------------------------------------------------------------------------
mkdir -p "$W/app_ok/src"
cat > "$W/app_ok/pion.toml" <<TOML
[package]
name = "app_ok"
version = "0.1.0"

[dependencies]
os = { std = true }
local_native = { path = "../local_native" }
ext_pure = { git = "file://$W/ext_pure", rev = "$EXT_PURE_REV" }
TOML
cat > "$W/app_ok/src/main.pion" <<'PION'
import "os"
import "local_native"
import "ext_pure"

pub fn main(world : World) -> Int {
  let _ = os::pid(world)
  io_println(world, (local_native::value() + ext_pure::ok_val().to_int64()).to_string())
  0
}
PION
cat > "$W/app_ok/src/app_test.pion" <<'PION'
test "trusted_and_pure_ext" {
  debug_assert(local_native::value() == 1L, "local")
  debug_assert(ext_pure::ok_val() == 7, "pure")
}
PION
OUT=$("$PIONC" check --json "$W/app_ok") || fail "app_ok check failed: $OUT"
expect_has "$OUT" '"ok":true' "app_ok check"
"$PIONC" build -o "$W/app_ok_bin" "$W/app_ok" >/dev/null || fail "app_ok build failed"
[ "$("$W/app_ok_bin")" = "8" ] || fail "app_ok runtime output mismatch"
OUT=$("$PIONC" test --json "$W/app_ok") || fail "app_ok test failed: $OUT"
expect_has "$OUT" '"failed":0' "app_ok test"
echo "[PASS] case 1: std, local path native, and pure external git dep allowed without allow_deps"

# ---------------------------------------------------------------------------
# Case 2: [link] c_sources & [link] libs denied across check/server/build/run/test/lint
# ---------------------------------------------------------------------------
mkdir -p "$W/app_c/src"
cat > "$W/app_c/pion.toml" <<TOML
[package]
name = "app_c"
version = "0.1.0"

[dependencies]
ext_mid = { git = "file://$W/ext_mid", rev = "$EXT_MID_REV" }
ext_libs = { git = "file://$W/ext_libs", rev = "$EXT_LIBS_REV" }
TOML
cat > "$W/app_c/src/main.pion" <<'PION'
import "ext_mid"
import "ext_libs"

pub fn main(world : World) -> Int {
  io_println(world, (ext_mid::value() + ext_libs::value()).to_string())
  0
}
PION
cat > "$W/app_c/src/app_test.pion" <<'PION'
test "ok" { debug_assert(true, "ok") }
PION
OUT=$(run_fail "$PIONC" check --json "$W/app_c")
expect_has "$OUT" '"code":"E_EXTERNAL_NATIVE_DENIED"' "check --json denied code"
expect_has "$OUT" '[link].c_sources' "check mentions c_sources"
expect_has "$OUT" '[link].libs' "check mentions libs"
expect_has "$OUT" 'ignoring [native].allow_deps in non-root manifest' "transitive allow_deps ignored note"
expect_has "$OUT" 'add \"ext_c\" to [native] allow_deps in root pion.toml' "check JSON fix hint"
OUT=$(run_fail "$PIONC" build "$W/app_c")
expect_has "$OUT" 'E_EXTERNAL_NATIVE_DENIED' "build denied"
expect_has "$OUT" 'add "ext_c" to [native] allow_deps in root pion.toml' "build fix hint"
OUT=$(run_fail "$PIONC" run "$W/app_c")
expect_has "$OUT" 'E_EXTERNAL_NATIVE_DENIED' "run denied"
OUT=$(run_fail "$PIONC" test --json "$W/app_c")
expect_has "$OUT" '"code":"E_EXTERNAL_NATIVE_DENIED"' "test denied"
OUT=$(run_fail "$PIONC" lint --json "$W/app_c")
expect_has "$OUT" '"code":"E_EXTERNAL_NATIVE_DENIED"' "lint denied"
OUT=$(run_fail "$PIONC" check --server "$W/app_c")
expect_has "$OUT" 'E_EXTERNAL_NATIVE_DENIED' "check --server startup denied"
echo "[PASS] case 2: [link] c_sources/libs & transitive self-auth denied across all commands"

# ---------------------------------------------------------------------------
# Case 3: extern "C" only (no [link]) + alias vs canonical package name
# ---------------------------------------------------------------------------
mkdir -p "$W/app_ext_only/src"
cat > "$W/app_ext_only/pion.toml" <<TOML
[package]
name = "app_ext_only"
version = "0.1.0"

[dependencies]
my_alias = { package = "ext_only", git = "file://$W/ext_only", rev = "$EXT_ONLY_REV" }

[native]
allow_deps = ["my_alias"]
TOML
cat > "$W/app_ext_only/src/main.pion" <<'PION'
import "my_alias"

pub fn main(world : World) -> Int {
  io_println(world, my_alias::pos(-5).to_string())
  0
}
PION
cat > "$W/app_ext_only/src/t_test.pion" <<'PION'
test "pos" { debug_assert(my_alias::pos(-5) == 5, "pos") }
PION
OUT=$(run_fail "$PIONC" check --json "$W/app_ext_only")
expect_has "$OUT" '"code":"E_EXTERNAL_NATIVE_DENIED"' "alias does not authorize canonical name"
expect_has "$OUT" 'extern \"C\" fn c_abs' "extern C trigger reported"
expect_has "$OUT" 'add \"ext_only\" to [native] allow_deps in root pion.toml' "fix names canonical package"
OUT=$(run_fail "$PIONC" build "$W/app_ext_only")
expect_has "$OUT" 'E_EXTERNAL_NATIVE_DENIED' "extern-only build denied"
OUT=$(run_fail "$PIONC" test --json "$W/app_ext_only")
expect_has "$OUT" '"code":"E_EXTERNAL_NATIVE_DENIED"' "extern-only test denied"

cat > "$W/app_ext_only/pion.toml" <<TOML
[package]
name = "app_ext_only"
version = "0.1.0"

[dependencies]
my_alias = { package = "ext_only", git = "file://$W/ext_only", rev = "$EXT_ONLY_REV" }

[native]
allow_deps = ["ext_only"]
TOML
OUT=$("$PIONC" check --json "$W/app_ext_only") || fail "app_ext_only check with allow_deps failed: $OUT"
expect_has "$OUT" '"ok":true' "app_ext_only check allowed"
"$PIONC" build -o "$W/app_ext_only_bin" "$W/app_ext_only" >/dev/null || fail "app_ext_only build failed"
[ "$("$W/app_ext_only_bin")" = "5" ] || fail "app_ext_only runtime mismatch"
OUT=$("$PIONC" test --json "$W/app_ext_only") || fail "app_ext_only test failed: $OUT"
expect_has "$OUT" '"failed":0' "app_ext_only test allowed"

# Removing allow_deps after warm cache must immediately fail (and fail check --server reload).
python3 - "$PIONC" "$W/app_ext_only" "$W/ext_only" "$EXT_ONLY_REV" <<'PY' || fail "server reload check failed"
import os, subprocess, sys
pionc, app_dir, ext_dir, ext_rev = sys.argv[1:5]
proc = subprocess.Popen(
    [pionc, "check", "--server", app_dir],
    stdin=subprocess.PIPE,
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
    text=True,
)
try:
    proc.stdin.write('{"id":1,"reload":true}\n')
    proc.stdin.flush()
    first = proc.stdout.readline()
    if '"reloaded":true' not in first:
        sys.stderr.write(f"expected initial reload ok, got: {first!r}\n")
        sys.exit(1)
    with open(os.path.join(app_dir, "pion.toml"), "w", encoding="utf-8") as f:
        f.write(
            '[package]\nname = "app_ext_only"\nversion = "0.1.0"\n\n'
            f'[dependencies]\nmy_alias = {{ package = "ext_only", git = "file://{ext_dir}", rev = "{ext_rev}" }}\n'
        )
    try:
        proc.stdin.write('{"id":10,"reload":true}\n{"id":11,"quit":true}\n')
        proc.stdin.flush()
    except BrokenPipeError:
        pass
    out, err = proc.communicate(timeout=30)
    combined = first + out + err
    if "E_EXTERNAL_NATIVE_DENIED" not in combined:
        sys.stderr.write(f"expected E_EXTERNAL_NATIVE_DENIED after reload, got: {combined!r}\n")
        sys.exit(1)
finally:
    if proc.poll() is None:
        proc.kill()
        proc.wait(timeout=10)
PY
OUT=$(run_fail "$PIONC" build "$W/app_ext_only")
expect_has "$OUT" 'E_EXTERNAL_NATIVE_DENIED' "warm CAS build rejects removed allow_deps"
echo "[PASS] case 3: extern-only gate, canonical name matching, and no stale CAS bypass"

# ---------------------------------------------------------------------------
# Case 4: transitive path subpackage inside git checkout + single-pkg allow
# ---------------------------------------------------------------------------
mkdir -p "$W/app_mono/src"
cat > "$W/app_mono/pion.toml" <<TOML
[package]
name = "app_mono"
version = "0.1.0"

[dependencies]
ext_top = { git = "file://$W/ext_mono", rev = "$EXT_MONO_REV", subdir = "top" }
TOML
cat > "$W/app_mono/src/main.pion" <<'PION'
import "ext_top"
pub fn main(world : World) -> Int {
  io_println(world, ext_top::value().to_string())
  0
}
PION
OUT=$(run_fail "$PIONC" check --json "$W/app_mono")
expect_has "$OUT" '"code":"E_EXTERNAL_NATIVE_DENIED"' "git subpackage denied"
expect_has "$OUT" 'ext_sub' "git subpackage name reported"

cat >> "$W/app_c/pion.toml" <<'TOML'

[native]
allow_deps = ["ext_c", "ext_libs"]
TOML
OUT=$("$PIONC" check --json "$W/app_c") || fail "app_c check with allow_deps failed: $OUT"
expect_has "$OUT" '"ok":true' "app_c check allowed"
"$PIONC" build -o "$W/app_c_bin" "$W/app_c" >/dev/null || fail "app_c build failed"
[ "$("$W/app_c_bin")" = "43" ] || fail "app_c runtime mismatch"
OUT=$("$PIONC" test --json "$W/app_c") || fail "app_c test failed: $OUT"
expect_has "$OUT" '"failed":0' "app_c test allowed"
echo "[PASS] case 4: git subpackage denied; single-package root allow_deps passes"

# ---------------------------------------------------------------------------
# Case 5: virtual workspace root vs member [native] allow_deps
# ---------------------------------------------------------------------------
mkdir -p "$W/ws/member/src"
cat > "$W/ws/pion.toml" <<'TOML'
[workspace]
members = ["member"]
TOML
cat > "$W/ws/member/pion.toml" <<TOML
[package]
name = "member"
version = "0.1.0"

[dependencies]
ext_c = { git = "file://$W/ext_c", rev = "$EXT_C_REV" }

[native]
allow_deps = ["ext_c"]
TOML
cat > "$W/ws/member/src/main.pion" <<'PION'
import "ext_c"
pub fn main(world : World) -> Int {
  io_println(world, ext_c::value().to_string())
  0
}
PION
cat > "$W/ws/member/src/member_test.pion" <<'PION'
test "ws_ext_c" { debug_assert(ext_c::value() == 40L, "ws") }
PION
OUT=$(run_fail "$PIONC" check --json "$W/ws")
expect_has "$OUT" '"code":"E_EXTERNAL_NATIVE_DENIED"' "member allow_deps ignored in virtual workspace"
expect_has "$OUT" 'ignoring [native].allow_deps in non-root manifest' "member ignored note"
OUT=$(run_fail "$PIONC" check --json "$W/ws/member")
expect_has "$OUT" '"code":"E_EXTERNAL_NATIVE_DENIED"' "member direct check still uses workspace root"
expect_has "$OUT" "/ws/pion.toml)" "member check names the workspace root manifest"
cp -R "$W/ws" "$W/ws_add_json"
cp -R "$W/ws" "$W/ws_add_txt"
OUT=$("$PIONC" add --json ext_only --git "file://$W/ext_only" --rev "$EXT_ONLY_REV" "$W/ws_add_json/member") || fail "member add --json failed: $OUT"
expect_has "$OUT" '"fix":"add \"ext_only\" to [native] allow_deps in root pion.toml (' "member add --json fix"
expect_has "$OUT" '/ws_add_json/pion.toml)"' "member add --json names the workspace root manifest"
OUT=$("$PIONC" add ext_only --git "file://$W/ext_only" --rev "$EXT_ONLY_REV" "$W/ws_add_txt/member" 2>&1) || fail "member add failed: $OUT"
expect_has "$OUT" '/ws_add_txt/pion.toml, not written automatically):' "member add names the workspace root manifest"

cat > "$W/ws/pion.toml" <<'TOML'
[workspace]
members = ["member"]

[native]
allow_deps = ["ext_c"]
TOML
OUT=$("$PIONC" check --json "$W/ws") || fail "ws check failed: $OUT"
expect_has "$OUT" '"ok":true' "virtual workspace root allow_deps check"
"$PIONC" build -o "$W/ws_bin" "$W/ws" >/dev/null || fail "ws build failed"
[ "$("$W/ws_bin")" = "40" ] || fail "ws runtime mismatch"
OUT=$("$PIONC" test --json "$W/ws") || fail "ws test failed: $OUT"
expect_has "$OUT" '"failed":0' "virtual workspace root allow_deps test"
OUT=$("$PIONC" check --json "$W/ws/member") || fail "ws member check failed: $OUT"
expect_has "$OUT" '"ok":true' "member check sees workspace root allow_deps"
echo "[PASS] case 5: virtual workspace root grants allow_deps; member manifest ignored"

# ---------------------------------------------------------------------------
# Case 6: [link.test] on external git dep ignored by build/check, denied by test
# ---------------------------------------------------------------------------
mkdir -p "$W/app_lt/src"
cat > "$W/app_lt/pion.toml" <<TOML
[package]
name = "app_lt"
version = "0.1.0"

[dependencies]
ext_link_test = { git = "file://$W/ext_link_test", rev = "$EXT_LT_REV" }
TOML
cat > "$W/app_lt/src/main.pion" <<'PION'
import "ext_link_test"
pub fn main(world : World) -> Int {
  io_println(world, ext_link_test::value().to_string())
  0
}
PION
cat > "$W/app_lt/src/lt_test.pion" <<'PION'
test "lt" { debug_assert(ext_link_test::value() == 5, "lt") }
PION
OUT=$("$PIONC" check --json "$W/app_lt") || fail "app_lt prod check should ignore [link.test]: $OUT"
expect_has "$OUT" '"ok":true' "prod check ignores [link.test]"
OUT=$(run_fail "$PIONC" test --json "$W/app_lt")
expect_has "$OUT" '"code":"E_EXTERNAL_NATIVE_DENIED"' "test load denies [link.test]"
expect_has "$OUT" '[link.test].libs' "test mentions [link.test].libs"
echo "[PASS] case 6: [link.test] ignored in production, denied in test loads"

# ---------------------------------------------------------------------------
# Case 7: pionc add warns & populates JSON without auto-writing allow_deps
# ---------------------------------------------------------------------------
mkdir -p "$W/app_add/src"
cat > "$W/app_add/pion.toml" <<'TOML'
[package]
name = "app_add"
version = "0.1.0"
TOML
cat > "$W/app_add/src/main.pion" <<'PION'
pub fn main() -> Int { 0 }
PION
ADD_JSON=$("$PIONC" add --json ext_c --git "file://$W/ext_c" --rev "$EXT_C_REV" "$W/app_add") || fail "pionc add --json failed: $ADD_JSON"
expect_has "$ADD_JSON" '"ok":true' "add --json ok"
expect_has "$ADD_JSON" '"native_deps_requiring_approval":[{' "add --json lists native dep"
expect_has "$ADD_JSON" '"package":"ext_c"' "add --json names ext_c"
expect_has "$ADD_JSON" '[link].c_sources' "add --json lists reason"
expect_has "$ADD_JSON" 'add \"ext_c\" to [native] allow_deps in root pion.toml' "add --json fix hint"
TOML_AFTER=$(cat "$W/app_add/pion.toml")
expect_not_has "$TOML_AFTER" '[native]' "add --json must not write [native]"
expect_not_has "$TOML_AFTER" 'allow_deps' "add --json must not write allow_deps"

mkdir -p "$W/app_add_txt/src"
cat > "$W/app_add_txt/pion.toml" <<'TOML'
[package]
name = "app_add_txt"
version = "0.1.0"
TOML
cat > "$W/app_add_txt/src/main.pion" <<'PION'
pub fn main() -> Int { 0 }
PION
ADD_TXT=$("$PIONC" add ext_only --git "file://$W/ext_only" --rev "$EXT_ONLY_REV" "$W/app_add_txt" 2>&1) || fail "pionc add text failed: $ADD_TXT"
expect_has "$ADD_TXT" 'warning: external dependency native code requires explicit approval' "add text warning"
expect_has "$ADD_TXT" 'allow_deps = ["ext_only"]' "add text snippet"
expect_not_has "$(cat "$W/app_add_txt/pion.toml")" 'allow_deps' "add text must not write allow_deps"
echo "[PASS] case 7: pionc add warns cleanly without auto-authorizing"

# ---------------------------------------------------------------------------
# Case 8: pionc update rejects newly introduced extern "C" and restores lock
# ---------------------------------------------------------------------------
mkdir -p "$W/app_upd/src"
cat > "$W/app_upd/pion.toml" <<TOML
[package]
name = "app_upd"
version = "0.1.0"

[dependencies]
ext_upd = { git = "file://$W/ext_upd" }
TOML
cat > "$W/app_upd/src/main.pion" <<'PION'
import "ext_upd"
pub fn main() -> Int { ext_upd::value() }
PION
git -C "$W/ext_upd" reset -q --hard "$EXT_UPD_V1"
"$PIONC" fetch --json "$W/app_upd" >/dev/null || fail "app_upd fetch v1 failed"
cp "$W/app_upd/pion.lock" "$W/lock_v1"
git -C "$W/ext_upd" reset -q --hard "$EXT_UPD_V2"
OUT=$(run_fail "$PIONC" update --json ext_upd "$W/app_upd")
expect_has "$OUT" '"code":"E_EXTERNAL_NATIVE_DENIED"' "update rejects newly introduced extern C"
cmp -s "$W/app_upd/pion.lock" "$W/lock_v1" || fail "failed update did not restore pion.lock"
echo "[PASS] case 8: pionc update rejects newly introduced native code and restores pion.lock"

# ---------------------------------------------------------------------------
# Case 9: root package built directly inside $PION_CACHE_DIR/git/checkouts/<rev>
# ---------------------------------------------------------------------------
CO_REV="1111111111111111111111111111111111111111"
OTHER_REV="2222222222222222222222222222222222222222"
CO_ROOT="$PION_CACHE_DIR/git/checkouts/$CO_REV"
OTHER_ROOT="$PION_CACHE_DIR/git/checkouts/$OTHER_REV"
mkdir -p "$CO_ROOT/packages/worker/src" "$CO_ROOT/packages/sub/src" "$CO_ROOT/packages/sub/csrc"
cat > "$CO_ROOT/packages/sub/pion.toml" <<'TOML'
[package]
name = "co_sub"
version = "0.1.0"

[link]
c_sources = ["csrc/sub.c"]
TOML
cat > "$CO_ROOT/packages/sub/csrc/sub.c" <<'EOF'
#include <stdint.h>
int64_t co_sub_val(void) { return 12; }
EOF
cat > "$CO_ROOT/packages/sub/src/lib.pion" <<'PION'
extern "C" fn co_sub_val() -> Int64
pub fn value() -> Int64 { unsafe { co_sub_val() } }
PION
cat > "$CO_ROOT/packages/worker/pion.toml" <<'TOML'
[package]
name = "co_worker"
version = "0.1.0"

[dependencies]
co_sub = { path = "../sub" }
TOML
cat > "$CO_ROOT/packages/worker/src/main.pion" <<'PION'
import "co_sub"
extern "C" fn c_abs(x : Int) -> Int = "abs"
pub fn main(world : World) -> Int {
  io_println(world, (co_sub::value() + unsafe { c_abs(-3) }.to_int64()).to_string())
  0
}
PION
"$PIONC" build -o "$W/co_worker_bin" "$CO_ROOT/packages/worker" >/dev/null || fail "checkout root build failed"
[ "$("$W/co_worker_bin")" = "15" ] || fail "checkout root runtime mismatch"

mkdir -p "$OTHER_ROOT/packages/other_sub/src" "$OTHER_ROOT/packages/other_sub/csrc"
cat > "$OTHER_ROOT/packages/other_sub/pion.toml" <<'TOML'
[package]
name = "other_sub"
version = "0.1.0"

[link]
c_sources = ["csrc/other.c"]
TOML
cat > "$OTHER_ROOT/packages/other_sub/csrc/other.c" <<'EOF'
#include <stdint.h>
int64_t other_sub_val(void) { return 1; }
EOF
cat > "$OTHER_ROOT/packages/other_sub/src/lib.pion" <<'PION'
extern "C" fn other_sub_val() -> Int64
pub fn value() -> Int64 { unsafe { other_sub_val() } }
PION
mkdir -p "$CO_ROOT/packages/worker_other/src"
cat > "$CO_ROOT/packages/worker_other/pion.toml" <<TOML
[package]
name = "co_worker_other"
version = "0.1.0"

[dependencies]
other_sub = { path = "../../../$OTHER_REV/packages/other_sub" }
TOML
cat > "$CO_ROOT/packages/worker_other/src/main.pion" <<'PION'
import "other_sub"
pub fn main() -> Int { other_sub::value().to_int() }
PION
OUT=$(run_fail "$PIONC" build -o "$W/co_worker_other_bin" "$CO_ROOT/packages/worker_other")
expect_has "$OUT" 'E_EXTERNAL_NATIVE_DENIED' "different checkout rev path dep denied"
expect_has "$OUT" 'other_sub' "different checkout rev dep name reported"

mkdir -p "$CO_ROOT/packages/worker_git/src"
cat > "$CO_ROOT/packages/worker_git/pion.toml" <<TOML
[package]
name = "co_worker_git"
version = "0.1.0"

[dependencies]
ext_c = { git = "file://$W/ext_c", rev = "$EXT_C_REV" }
TOML
cat > "$CO_ROOT/packages/worker_git/src/main.pion" <<'PION'
import "ext_c"
pub fn main() -> Int { ext_c::value().to_int() }
PION
OUT=$(run_fail "$PIONC" build -o "$W/co_worker_git_bin" "$CO_ROOT/packages/worker_git")
expect_has "$OUT" 'E_EXTERNAL_NATIVE_DENIED' "checkout root git native dep denied"
expect_has "$OUT" 'ext_c' "checkout root git native dep name reported"
echo "[PASS] case 9: checkout root and same-rev path dep pass; other rev and git dep denied"

# ---------------------------------------------------------------------------
# Case 10: numeric literal glued directly before `extern "C" fn` in git dep
# ---------------------------------------------------------------------------
mkdir -p "$W/ext_glued/src"
cat > "$W/ext_glued/pion.toml" <<'TOML'
[package]
name = "ext_glued"
version = "0.1.0"
TOML
cat > "$W/ext_glued/src/lib.pion" <<'PION'
let X : Int = 1extern "C" fn c_glued_probe() -> Int
PION
git_init_commit "$W/ext_glued"
EXT_GLUED_REV=$(git -C "$W/ext_glued" rev-parse HEAD)

mkdir -p "$W/app_glued/src"
cat > "$W/app_glued/pion.toml" <<TOML
[package]
name = "app_glued"
version = "0.1.0"

[dependencies]
ext_glued = { git = "file://$W/ext_glued", rev = "$EXT_GLUED_REV" }
TOML
cat > "$W/app_glued/src/main.pion" <<'PION'
import "ext_glued"
pub fn main() -> Int { 0 }
PION
OUT=$(run_fail "$PIONC" build -o "$W/app_glued_bin" "$W/app_glued")
expect_has "$OUT" 'E_EXTERNAL_NATIVE_DENIED' "glued numeric extern C git dep denied"
expect_has "$OUT" 'ext_glued' "glued numeric extern C dep name reported"
expect_has "$OUT" 'c_glued_probe' "glued numeric extern C fn name reported"
echo "[PASS] case 10: glued numeric extern \"C\" fn in git dep denied"

# ---------------------------------------------------------------------------
# Case 11: external git deps calling ambient file I/O builtins (fs_mmap_ro /
# fs_write_atomic_bytes) require [native] allow_deps and report AMBIENT_IO
# ---------------------------------------------------------------------------
mkdir -p "$W/ext_mmap/src" "$W/ext_fwa/src" "$W/ext_upd_aio/src" "$W/local_aio/src"
cat > "$W/ext_mmap/pion.toml" <<'TOML'
[package]
name = "ext_mmap"
version = "0.1.0"
TOML
cat > "$W/ext_mmap/src/lib.pion" <<'PION'
pub fn read_len(p : String) -> Int {
  match fs_mmap_ro(p) {
    Ok(bs) => bs.length()
    Err(_) => -1
  }
}
PION
git_init_commit "$W/ext_mmap"
EXT_MMAP_REV=$(git -C "$W/ext_mmap" rev-parse HEAD)

cat > "$W/ext_fwa/pion.toml" <<'TOML'
[package]
name = "ext_fwa"
version = "0.1.0"
TOML
cat > "$W/ext_fwa/src/lib.pion" <<'PION'
pub fn write_tag(p : String, s : String) -> Int {
  let bs = ImmBytes::from_string(s)
  match p |> fs_write_atomic_bytes(bs) {
    Ok(_) => bs.length()
    Err(_) => -1
  }
}
PION
git_init_commit "$W/ext_fwa"
EXT_FWA_REV=$(git -C "$W/ext_fwa" rev-parse HEAD)

cat > "$W/ext_upd_aio/pion.toml" <<'TOML'
[package]
name = "ext_upd_aio"
version = "0.1.0"
TOML
cat > "$W/ext_upd_aio/src/lib.pion" <<'PION'
pub fn val(p : String) -> Int { 1 }
PION
git_init_commit "$W/ext_upd_aio"
EXT_UPD_AIO_V1=$(git -C "$W/ext_upd_aio" rev-parse HEAD)
cat > "$W/ext_upd_aio/src/lib.pion" <<'PION'
pub fn val(p : String) -> Int {
  let _ = "\{fs_mmap_ro(p).is_ok()}"
  1
}
PION
git -C "$W/ext_upd_aio" add -A
git -C "$W/ext_upd_aio" commit -q -m "add ambient io"
EXT_UPD_AIO_V2=$(git -C "$W/ext_upd_aio" rev-parse HEAD)

cat > "$W/local_aio/pion.toml" <<'TOML'
[package]
name = "local_aio"
version = "0.1.0"
TOML
cat > "$W/local_aio/src/lib.pion" <<'PION'
pub fn roundtrip(p : String, s : String) -> Int {
  let bs = ImmBytes::from_string(s)
  match fs_write_atomic_bytes(p, bs) {
    Ok(_) => match fs_mmap_ro(p) {
      Ok(got) => got.length()
      Err(_) => -1
    }
    Err(_) => -1
  }
}
PION

mkdir -p "$W/app_aio/src"
cat > "$W/app_aio/pion.toml" <<TOML
[package]
name = "app_aio"
version = "0.1.0"

[dependencies]
ext_mmap = { git = "file://$W/ext_mmap", rev = "$EXT_MMAP_REV" }
ext_fwa = { git = "file://$W/ext_fwa", rev = "$EXT_FWA_REV" }
TOML
cat > "$W/app_aio/src/main.pion" <<TOML
import "ext_mmap"
import "ext_fwa"

pub fn main(world : World) -> Int {
  let p = "$W/aio_probe.txt"
  let wn = ext_fwa::write_tag(p, "hello")
  let rn = ext_mmap::read_len(p)
  io_println(world, wn.to_string() + ":" + rn.to_string())
  0
}
TOML
cat > "$W/app_aio/src/aio_test.pion" <<'PION'
test "ok" { debug_assert(true, "ok") }
PION

OUT=$(run_fail "$PIONC" check --json "$W/app_aio")
expect_has "$OUT" '"code":"E_EXTERNAL_NATIVE_DENIED"' "aio check denied"
expect_has "$OUT" 'ambient file I/O builtin fs_mmap_ro' "aio check mentions fs_mmap_ro"
expect_has "$OUT" 'ambient file I/O builtin fs_write_atomic_bytes' "aio check mentions fs_write_atomic_bytes"
OUT=$(run_fail "$PIONC" build "$W/app_aio")
expect_has "$OUT" 'E_EXTERNAL_NATIVE_DENIED' "aio build denied"
OUT=$(run_fail "$PIONC" run "$W/app_aio")
expect_has "$OUT" 'E_EXTERNAL_NATIVE_DENIED' "aio run denied"
OUT=$(run_fail "$PIONC" test --json "$W/app_aio")
expect_has "$OUT" '"code":"E_EXTERNAL_NATIVE_DENIED"' "aio test denied"
OUT=$(run_fail "$PIONC" lint --json "$W/app_aio")
expect_has "$OUT" '"code":"E_EXTERNAL_NATIVE_DENIED"' "aio lint denied"
OUT=$(run_fail "$PIONC" fetch --json "$W/app_aio")
expect_has "$OUT" '"code":"E_EXTERNAL_NATIVE_DENIED"' "aio fetch denied"
OUT=$(run_fail "$PIONC" check --server "$W/app_aio")
expect_has "$OUT" 'E_EXTERNAL_NATIVE_DENIED' "aio check --server denied"
OUT=$(run_fail "$PIONC" audit --include-deps --json "$W/app_aio")
expect_has "$OUT" '"code":"E_EXTERNAL_NATIVE_DENIED"' "aio audit --include-deps denied"

mkdir -p "$W/app_aio_add/src"
cat > "$W/app_aio_add/pion.toml" <<'TOML'
[package]
name = "app_aio_add"
version = "0.1.0"
TOML
cat > "$W/app_aio_add/src/main.pion" <<'PION'
pub fn main() -> Int { 0 }
PION
ADD_AIO=$("$PIONC" add --json ext_mmap --git "file://$W/ext_mmap" --rev "$EXT_MMAP_REV" "$W/app_aio_add") || fail "aio add --json failed: $ADD_AIO"
expect_has "$ADD_AIO" '"native_deps_requiring_approval":[{' "aio add lists native dep"
expect_has "$ADD_AIO" 'ambient file I/O builtin fs_mmap_ro' "aio add lists fs_mmap_ro"
expect_not_has "$(cat "$W/app_aio_add/pion.toml")" 'allow_deps' "aio add must not auto-write allow_deps"

# With root [native] allow_deps, build/run/test pass and audit reports AMBIENT_IO.
cat >> "$W/app_aio/pion.toml" <<'TOML'

[native]
allow_deps = ["ext_mmap", "ext_fwa"]
TOML
OUT=$("$PIONC" check --json "$W/app_aio") || fail "app_aio check allowed failed: $OUT"
expect_has "$OUT" '"ok":true' "app_aio check allowed"
"$PIONC" build -o "$W/app_aio_bin" "$W/app_aio" >/dev/null || fail "app_aio build allowed failed"
[ "$("$W/app_aio_bin")" = "5:5" ] || fail "app_aio runtime mismatch"
OUT=$("$PIONC" test --json "$W/app_aio") || fail "app_aio test allowed failed: $OUT"
expect_has "$OUT" '"failed":0' "app_aio test allowed"
AUD_JSON=$("$PIONC" audit --include-deps --json "$W/app_aio") || fail "app_aio audit failed: $AUD_JSON"
python3 - "$AUD_JSON" <<'PY' || fail "app_aio audit JSON mismatch: $AUD_JSON"
import json, sys
data = json.loads(sys.argv[1])
assert data["ok"] is True, data
pkgs = {p["name"]: p for p in data["packages"]}
assert pkgs["ext_mmap"]["status"] == "AMBIENT_IO", pkgs["ext_mmap"]
assert pkgs["ext_mmap"]["ambient_io_ops"][0]["kind"] == "ambient_io", pkgs["ext_mmap"]
assert pkgs["ext_mmap"]["ambient_io_ops"][0]["symbol"] == "fs_mmap_ro", pkgs["ext_mmap"]
assert pkgs["ext_fwa"]["status"] == "AMBIENT_IO", pkgs["ext_fwa"]
assert pkgs["ext_fwa"]["ambient_io_ops"][0]["symbol"] == "fs_write_atomic_bytes", pkgs["ext_fwa"]
PY
AUD_TXT=$("$PIONC" audit --include-deps "$W/app_aio") || fail "app_aio audit text failed: $AUD_TXT"
expect_has "$AUD_TXT" 'ext_mmap AMBIENT_IO ' "audit text ext_mmap AMBIENT_IO"
expect_has "$AUD_TXT" '    ambient_io ' "audit text lists ambient_io site"

# Local path dep and root package calling ambient IO remain allowed without allow_deps.
mkdir -p "$W/app_local_aio/src"
cat > "$W/app_local_aio/pion.toml" <<'TOML'
[package]
name = "app_local_aio"
version = "0.1.0"

[dependencies]
local_aio = { path = "../local_aio" }
TOML
cat > "$W/app_local_aio/src/main.pion" <<TOML
import "local_aio"
pub fn main(world : World) -> Int {
  let n = local_aio::roundtrip("$W/local_aio_probe.txt", "ok!")
  io_println(world, n.to_string())
  0
}
TOML
"$PIONC" build -o "$W/app_local_aio_bin" "$W/app_local_aio" >/dev/null || fail "app_local_aio build failed"
[ "$("$W/app_local_aio_bin")" = "3" ] || fail "app_local_aio runtime mismatch"
LOCAL_AUD=$("$PIONC" audit --include-deps --json "$W/app_local_aio") || fail "local_aio audit failed: $LOCAL_AUD"
expect_has "$LOCAL_AUD" '"status":"AMBIENT_IO"' "local_aio audit reports AMBIENT_IO"

# Updating a previously pure dep (warm hstat cache) to call fs_mmap_ro fails and restores lock.
mkdir -p "$W/app_upd_aio/src"
cat > "$W/app_upd_aio/pion.toml" <<TOML
[package]
name = "app_upd_aio"
version = "0.1.0"

[dependencies]
ext_upd_aio = { git = "file://$W/ext_upd_aio" }
TOML
cat > "$W/app_upd_aio/src/main.pion" <<'PION'
import "ext_upd_aio"
pub fn main() -> Int { ext_upd_aio::val("x") }
PION
git -C "$W/ext_upd_aio" reset -q --hard "$EXT_UPD_AIO_V1"
"$PIONC" fetch --json "$W/app_upd_aio" >/dev/null || fail "app_upd_aio fetch v1 failed"
cp "$W/app_upd_aio/pion.lock" "$W/lock_aio_v1"
git -C "$W/ext_upd_aio" reset -q --hard "$EXT_UPD_AIO_V2"
OUT=$(run_fail "$PIONC" update --json ext_upd_aio "$W/app_upd_aio")
expect_has "$OUT" '"code":"E_EXTERNAL_NATIVE_DENIED"' "update rejects newly introduced fs_mmap_ro"
expect_has "$OUT" 'ambient file I/O builtin fs_mmap_ro' "update mentions fs_mmap_ro"
cmp -s "$W/app_upd_aio/pion.lock" "$W/lock_aio_v1" || fail "failed aio update did not restore pion.lock"
# Mixed extern "C" fn + ambient file I/O split across two files must always report extern "C" first and keep both.
mkdir -p "$W/ext_mix_io_first/src"
cat > "$W/ext_mix_io_first/pion.toml" <<'TOML'
[package]
name = "ext_mix_io_first"
version = "0.1.0"
TOML
cat > "$W/ext_mix_io_first/src/a_io.pion" <<'PION'
pub fn peek(p : String) -> Int {
  match fs_mmap_ro(p) {
    Ok(b) => b.length()
    Err(_) => -1
  }
}
PION
cat > "$W/ext_mix_io_first/src/native.pion" <<'PION'
extern "C" fn mix_hook_a() -> Int
PION
git -C "$W/ext_mix_io_first" init -q
git -C "$W/ext_mix_io_first" config user.name test
git -C "$W/ext_mix_io_first" config user.email test@example.com
git -C "$W/ext_mix_io_first" add .
git -C "$W/ext_mix_io_first" commit -q -m init
EXT_MIX_IO_REV=$(git -C "$W/ext_mix_io_first" rev-parse HEAD)

mkdir -p "$W/ext_mix_nat_first/src"
cat > "$W/ext_mix_nat_first/pion.toml" <<'TOML'
[package]
name = "ext_mix_nat_first"
version = "0.1.0"
TOML
cat > "$W/ext_mix_nat_first/src/a_native.pion" <<'PION'
extern "C" fn mix_hook_b() -> Int
PION
cat > "$W/ext_mix_nat_first/src/z_io.pion" <<'PION'
pub fn save(p : String, s : String) -> Int {
  match fs_write_atomic_bytes(p, ImmBytes::from_string(s)) {
    Ok(_) => s.length()
    Err(_) => -1
  }
}
PION
git -C "$W/ext_mix_nat_first" init -q
git -C "$W/ext_mix_nat_first" config user.name test
git -C "$W/ext_mix_nat_first" config user.email test@example.com
git -C "$W/ext_mix_nat_first" add .
git -C "$W/ext_mix_nat_first" commit -q -m init
EXT_MIX_NAT_REV=$(git -C "$W/ext_mix_nat_first" rev-parse HEAD)

for MIX_CASE in "ext_mix_io_first:$EXT_MIX_IO_REV:mix_hook_a:fs_mmap_ro" "ext_mix_nat_first:$EXT_MIX_NAT_REV:mix_hook_b:fs_write_atomic_bytes"; do
  MIX_NAME=${MIX_CASE%%:*}
  MIX_REST=${MIX_CASE#*:}
  MIX_REV=${MIX_REST%%:*}
  MIX_REST=${MIX_REST#*:}
  MIX_HOOK=${MIX_REST%%:*}
  MIX_SYM=${MIX_REST#*:}
  MIX_APP="$W/app_$MIX_NAME"
  mkdir -p "$MIX_APP/src"
  cat > "$MIX_APP/pion.toml" <<TOML
[package]
name = "app_$MIX_NAME"
version = "0.1.0"

[dependencies]
$MIX_NAME = { git = "file://$W/$MIX_NAME", rev = "$MIX_REV" }
TOML
  cat > "$MIX_APP/src/main.pion" <<PION
import "$MIX_NAME"
pub fn main() -> Int { 0 }
PION
  OUT=$(run_fail "$PIONC" check --json "$MIX_APP")
  expect_has "$OUT" '"code":"E_EXTERNAL_NATIVE_DENIED"' "$MIX_NAME check denied"
  python3 - "$OUT" "$MIX_HOOK" "$MIX_SYM" <<'PY' || fail "$MIX_NAME ordering mismatch: $OUT"
import json, sys
out, hook, sym = sys.argv[1], sys.argv[2], sys.argv[3]
data = json.loads(out)
assert data.get("ok") is False and data.get("code") == "E_EXTERNAL_NATIVE_DENIED", data
msg = data.get("error", "")
ext_needle = f'extern "C" fn {hook}'
aio_needle = f'ambient file I/O builtin {sym}'
i_ext = msg.find(ext_needle)
i_aio = msg.find(aio_needle)
assert i_ext >= 0, f"missing {ext_needle!r} in {msg!r}"
assert i_aio >= 0, f"missing {aio_needle!r} in {msg!r}"
assert i_ext < i_aio, f"expected extern C before ambient IO ({i_ext} < {i_aio}) in {msg!r}"
PY
done

echo "[PASS] case 11: external ambient file IO gate, allow_deps, AMBIENT_IO audit, and local path zero-break"

echo "[PASS] external_native_gate"
