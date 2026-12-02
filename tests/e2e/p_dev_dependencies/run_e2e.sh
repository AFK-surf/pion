#!/bin/sh
# E2E: `[dev-dependencies]` in `pion.toml` (SPEC.md §6).
# Verifies:
#   1. `pionc test` loads the tested package's `[dev-dependencies]` (path, git and
#      `{ workspace = true }`), and `*_test.pion` files can import them.
#   2. `pionc build` / `run` / `check` never load, compile or link them: they keep
#      working with every dev-dependency directory deleted, and no dev-only
#      package symbol is linked into the production binary.
#   3. A production `.pion` file importing a dev-dependency fails with
#      `E_UNKNOWN_PACKAGE` under `build` and `E_DEV_DEPENDENCY_IMPORT` under `test`.
#   4. Dev-dependencies are not transitive: testing a downstream package never
#      loads its dependencies' `[dev-dependencies]`.
#   5. `pion.lock` records git dev-dependencies (`test` / `fetch`), production
#      `build --locked` keeps them without rewriting the lock, and
#      `test --locked --offline` resolves them from the lock.
#   6. A name in both `[dependencies]` and `[dev-dependencies]` is rejected.
#   7. `pionc add --dev` / `update` / `remove` edit `[dev-dependencies]` in place,
#      `pionc lint` and `pionc test --deps` see the dev-dependencies of the
#      packages whose tests they compile.
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*|[A-Za-z]:/*) ;;
  *) PIONC="$(pwd)/$PIONC" ;;
esac
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
export PION_WASM_RT="${PION_WASM_RT:-$ROOT_DIR/runtime/pion_wasm_rt.mjs}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export PION_CACHE_DIR="$TMP/cas"
export PION_REGISTRY=off
mkdir -p "$PION_CACHE_DIR"
G="git -c user.name=pion-e2e -c user.email=e2e@pion.invalid -c init.defaultBranch=main -c commit.gpgsign=false -c tag.gpgsign=false"

fail() { echo "FAIL: $*" >&2; exit 1; }
run_fail() { # run_fail <cmd...>: the command must fail; prints stdout+stderr
  set +e
  RF_OUT=$("$@" 2>&1)
  RF_EC=$?
  set -e
  [ "$RF_EC" != 0 ] || fail "expected failure: $* -> $RF_OUT"
  printf '%s' "$RF_OUT"
}

W="$TMP/w"
mkdir -p "$W/core_lib/src" "$W/helper_test_only/src" "$W/app/src" "$W/host/src"

cat > "$W/core_lib/pion.toml" <<'EOF'
[package]
name = "core_lib"
version = "0.1.0"
EOF
cat > "$W/core_lib/src/lib.pion" <<'EOF'
pub fn base() -> Int {
  40
}
EOF

cat > "$W/helper_test_only/pion.toml" <<'EOF'
[package]
name = "helper_test_only"
version = "0.1.0"

[dependencies]
core_lib = { path = "../core_lib" }
EOF
cat > "$W/helper_test_only/src/lib.pion" <<'EOF'
import "core_lib"

pub fn dev_only_fixture_marker_fn() -> Int {
  core_lib::base() + 2
}
EOF

# Git dev-dependency: a bare repo served over file://.
mkdir -p "$TMP/src/gitfix/src"
cat > "$TMP/src/gitfix/pion.toml" <<'EOF'
[package]
name = "gitfix"
version = "1.0.0"
EOF
printf 'pub fn git_fixture() -> Int {\n  7\n}\n' > "$TMP/src/gitfix/src/lib.pion"
(cd "$TMP/src/gitfix" && $G init -q && $G add -A && $G commit -q -m v1 && $G tag v1)
git clone -q --bare "$TMP/src/gitfix" "$TMP/gitfix.git"
GIT_URL="file://$TMP/gitfix.git"

cat > "$W/app/pion.toml" <<EOF
[package]
name = "app"
version = "0.1.0"

[dependencies]
core_lib = { path = "../core_lib" }

[dev-dependencies]
helper_test_only = { path = "../helper_test_only" }
gitfix = { git = "$GIT_URL", tag = "v1" }
EOF
cat > "$W/app/src/main.pion" <<'EOF'
import "core_lib"

pub fn answer() -> Int {
  core_lib::base() + 2
}

fn main(w : World) -> Unit {
  io_println(w, answer().to_string())
}
EOF
cat > "$W/app/src/main_test.pion" <<'EOF'
import "helper_test_only"
import "gitfix"

test "dev-dependencies are visible to test files" {
  if answer() != helper_test_only::dev_only_fixture_marker_fn() {
    panic("answer mismatch")
  }
  if gitfix::git_fixture() != 7 {
    panic("git fixture mismatch")
  }
}
EOF

cat > "$W/host/pion.toml" <<'EOF'
[package]
name = "host"
version = "0.1.0"

[dependencies]
app = { path = "../app" }
EOF
cat > "$W/host/src/lib.pion" <<'EOF'
import "app"

pub fn doubled() -> Int {
  app::answer() * 2
}
EOF
cat > "$W/host/src/lib_test.pion" <<'EOF'
test "host test" {
  if doubled() != 84 {
    panic("doubled mismatch")
  }
}
EOF

# --- 1. pionc test loads dev-dependencies (path + git) ------------------------
OUT=$("$PIONC" test --json "$W/app") || fail "pionc test app: $OUT"
printf '%s' "$OUT" | grep -q '"passed":1' || fail "pionc test app did not pass 1 test: $OUT"
if command -v node >/dev/null 2>&1; then
  OUT=$("$PIONC" test --json --target wasm32 "$W/app") || fail "pionc test --target wasm32 app: $OUT"
  printf '%s' "$OUT" | grep -q '"passed":1' || fail "wasm32 test did not pass: $OUT"
fi
grep -q 'name = "gitfix"' "$W/app/pion.lock" || fail "pion.lock misses the git dev-dependency: $(cat "$W/app/pion.lock")"
LOCK_AFTER_TEST=$(cat "$W/app/pion.lock")

# --- 2. production commands never touch dev-dependencies ----------------------
"$PIONC" build -o "$TMP/app_bin" "$W/app" >/dev/null || fail "pionc build app"
[ "$("$TMP/app_bin")" = "42" ] || fail "app binary output"
SYMS=$(nm "$TMP/app_bin") || fail "nm app_bin"
printf '%s' "$SYMS" | grep -q 'core_ulib.*fn_base' || fail "positive control: core_lib::base symbol missing from app_bin"
if printf '%s' "$SYMS" | grep -q 'dev_uonly_ufixture\|git_ufixture\|helper_utest_uonly\|gitfix'; then
  fail "production binary links dev-dependency code"
fi
"$PIONC" build --locked -o "$TMP/app_bin2" "$W/app" >/dev/null || fail "pionc build --locked keeps the dev entries of pion.lock"
[ "$(cat "$W/app/pion.lock")" = "$LOCK_AFTER_TEST" ] || fail "pionc build rewrote pion.lock"
mv "$W/helper_test_only" "$TMP/helper_moved"
mv "$TMP/gitfix.git" "$TMP/gitfix_moved.git"
rm -rf "$PION_CACHE_DIR/git"
"$PIONC" build -o "$TMP/app_bin3" "$W/app" >/dev/null || fail "pionc build loaded a dev-dependency"
"$PIONC" check "$W/app" >/dev/null || fail "pionc check loaded a dev-dependency"
[ "$("$PIONC" run "$W/app")" = "42" ] || fail "pionc run loaded a dev-dependency"
OUT=$(run_fail "$PIONC" test "$W/app")
printf '%s' "$OUT" | grep -q 'helper_test_only' || fail "pionc test without the dev-dependency should name it: $OUT"
[ "$(cat "$W/app/pion.lock")" = "$LOCK_AFTER_TEST" ] || fail "production commands rewrote pion.lock"

# --- 4. not transitive: host's tests never load app's dev-dependencies --------
OUT=$("$PIONC" test --json "$W/host") || fail "pionc test host loaded app's dev-dependencies: $OUT"
printf '%s' "$OUT" | grep -q '"passed":1' || fail "host test did not pass: $OUT"
mv "$TMP/helper_moved" "$W/helper_test_only"
mv "$TMP/gitfix_moved.git" "$TMP/gitfix.git"

# --- 5. lock: fetch records git dev-deps; test --locked --offline uses them ---
rm -f "$W/app/pion.lock"
"$PIONC" build -o "$TMP/app_bin4" "$W/app" >/dev/null || fail "pionc build without lock"
if [ -f "$W/app/pion.lock" ]; then fail "build of a package without git [dependencies] wrote pion.lock"; fi
"$PIONC" fetch "$W/app" >/dev/null || fail "pionc fetch"
grep -q 'name = "gitfix"' "$W/app/pion.lock" || fail "pionc fetch did not lock the git dev-dependency"
OUT=$("$PIONC" test --json --locked --offline "$W/app") || fail "pionc test --locked --offline: $OUT"
printf '%s' "$OUT" | grep -q '"passed":1' || fail "locked offline test: $OUT"

# --- 3. production code importing a dev-dependency is a compile error ---------
cp "$W/app/src/main.pion" "$TMP/main.pion.bak"
{ printf 'import "helper_test_only"\n\n'; cat "$TMP/main.pion.bak"; } > "$W/app/src/main.pion"
OUT=$(run_fail "$PIONC" build -o "$TMP/bad_bin" "$W/app")
printf '%s' "$OUT" | grep -q 'E_UNKNOWN_PACKAGE' || fail "build: expected E_UNKNOWN_PACKAGE: $OUT"
printf '%s' "$OUT" | grep -q 'helper_test_only' || fail "build: error should name the package: $OUT"
OUT=$(run_fail "$PIONC" check "$W/app")
printf '%s' "$OUT" | grep -q 'E_UNKNOWN_PACKAGE' || fail "check: expected E_UNKNOWN_PACKAGE: $OUT"
OUT=$(run_fail "$PIONC" test --json "$W/app")
printf '%s' "$OUT" | grep -q 'E_DEV_DEPENDENCY_IMPORT' || fail "test: expected E_DEV_DEPENDENCY_IMPORT: $OUT"
printf '%s' "$OUT" | grep -q 'main.pion' || fail "test: error should point at main.pion: $OUT"
cp "$TMP/main.pion.bak" "$W/app/src/main.pion"

# --- 7. add --dev / update / remove, lint, test --deps ------------------------
OUT=$("$PIONC" lint --json "$W/app" 2>&1) || fail "pionc lint app: $OUT"
if printf '%s' "$OUT" | grep -q 'E_UNKNOWN_PACKAGE\|E_DEV_DEPENDENCY_IMPORT'; then fail "lint: $OUT"; fi
OUT=$("$PIONC" test --json --deps "$W/host") || fail "pionc test --deps host: $OUT"
printf '%s' "$OUT" | grep -q '"passed":2' || fail "test --deps host should run app's test too: $OUT"
OUT=$(run_fail "$PIONC" add --json core_lib --dev --path ../core_lib "$W/app")
printf '%s' "$OUT" | grep -q 'already in \[dependencies\]' || fail "add --dev of a [dependencies] entry: $OUT"
OUT=$("$PIONC" add --json --dev gitfix --git "$GIT_URL" --branch main "$W/app") || fail "add --dev git: $OUT"
printf '%s' "$OUT" | grep -q '"dev":true' || fail "add --dev json: $OUT"
python3 - "$W/app/pion.toml" "$GIT_URL" <<'PY' || fail "add --dev did not rewrite [dev-dependencies] in place: $(cat "$W/app/pion.toml")"
import sys
text = open(sys.argv[1]).read()
prod, dev = text.split("[dev-dependencies]\n", 1)
assert "gitfix" not in prod, prod
assert 'gitfix = { git = "%s", branch = "main" }\n' % sys.argv[2] in dev, dev
assert "tag = " not in dev, dev
PY
OLD_REV=$(git -C "$TMP/src/gitfix" rev-parse HEAD)
grep -q "$OLD_REV" "$W/app/pion.lock" || fail "lock misses the branch-pinned gitfix rev"
grep -q 'ref = "branch:main"' "$W/app/pion.lock" || fail "lock misses ref branch:main: $(cat "$W/app/pion.lock")"
printf 'pub fn git_fixture() -> Int {\n  7\n}\n\npub fn v2() -> Int {\n  2\n}\n' > "$TMP/src/gitfix/src/lib.pion"
(cd "$TMP/src/gitfix" && $G commit -q -am v2 && $G push -q "$TMP/gitfix.git" main)
NEW_REV=$(git -C "$TMP/src/gitfix" rev-parse HEAD)
"$PIONC" update --json gitfix "$W/app" >/dev/null || fail "update dev git dependency"
grep -q "$NEW_REV" "$W/app/pion.lock" || fail "update did not move the dev dependency: $(cat "$W/app/pion.lock")"
OUT=$("$PIONC" test --json --locked "$W/app") || fail "test after update: $OUT"
"$PIONC" remove --json gitfix "$W/app" >/dev/null || fail "remove dev dependency"
if grep -q 'gitfix' "$W/app/pion.toml"; then fail "remove left gitfix in pion.toml"; fi
if grep -q 'gitfix' "$W/app/pion.lock" 2>/dev/null; then fail "remove did not prune gitfix from pion.lock"; fi
grep -q 'helper_test_only' "$W/app/pion.toml" || fail "remove dropped another dev dependency"

# --- workspace: { workspace = true } dev-dependency, members tested ----------
WS="$TMP/ws"
mkdir -p "$WS/tools/fixture/src" "$WS/members/m1/src"
cat > "$WS/pion.toml" <<'EOF'
[workspace]
members = ["members/*"]

[workspace.dependencies]
fixture = { path = "tools/fixture" }
EOF
cat > "$WS/tools/fixture/pion.toml" <<'EOF'
[package]
name = "fixture"
version = "0.1.0"
EOF
printf 'pub fn seven() -> Int {\n  7\n}\n' > "$WS/tools/fixture/src/lib.pion"
cat > "$WS/members/m1/pion.toml" <<'EOF'
[package]
name = "m1"
version = "0.1.0"

[dev-dependencies]
fixture = { workspace = true }
EOF
printf 'pub fn one() -> Int {\n  1\n}\n' > "$WS/members/m1/src/lib.pion"
cat > "$WS/members/m1/src/lib_test.pion" <<'EOF'
import "fixture"

test "workspace dev-dependency" {
  if one() + fixture::seven() != 8 {
    panic("sum")
  }
}
EOF
OUT=$("$PIONC" test --json "$WS") || fail "workspace test: $OUT"
printf '%s' "$OUT" | grep -q '"passed":1' || fail "workspace test did not pass: $OUT"
"$PIONC" check "$WS" >/dev/null || fail "workspace check"
mv "$WS/tools/fixture" "$TMP/fixture_moved"
"$PIONC" check "$WS" >/dev/null || fail "workspace check loaded a dev-dependency"
mv "$TMP/fixture_moved" "$WS/tools/fixture"

# --- a dev-dependency depending back on the tested package is a cycle ---------
mkdir -p "$TMP/cyc/a/src" "$TMP/cyc/b/src"
printf '[package]\nname = "cyc_a"\n\n[dev-dependencies]\ncyc_b = { path = "../b" }\n' > "$TMP/cyc/a/pion.toml"
printf '[package]\nname = "cyc_b"\n\n[dependencies]\ncyc_a = { path = "../a" }\n' > "$TMP/cyc/b/pion.toml"
printf 'pub fn a() -> Int {\n  1\n}\n' > "$TMP/cyc/a/src/lib.pion"
printf 'import "cyc_a"\n\npub fn b() -> Int {\n  cyc_a::a()\n}\n' > "$TMP/cyc/b/src/lib.pion"
printf 'test "t" {\n  if a() != 1 {\n    panic("a")\n  }\n}\n' > "$TMP/cyc/a/src/lib_test.pion"
"$PIONC" check "$TMP/cyc/a" >/dev/null || fail "check of cyc_a must ignore its dev-dependency"
OUT=$(run_fail "$PIONC" test --json "$TMP/cyc/a")
printf '%s' "$OUT" | grep -q 'E_IMPORT_CYCLE' || fail "dev-dependency cycle: expected E_IMPORT_CYCLE: $OUT"

# --- 6. manifest validation ---------------------------------------------------
cat >> "$W/core_lib/pion.toml" <<'EOF'

[dependencies]
dup = { path = "../dup" }

[dev-dependencies]
dup = { path = "../dup" }
EOF
OUT=$(run_fail "$PIONC" check "$W/core_lib")
printf '%s' "$OUT" | grep -q 'both \[dependencies\] and \[dev-dependencies\]' || fail "duplicate dev/prod dependency: $OUT"

echo "p_dev_dependencies: OK"
