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
#      `pionc lint`, `pionc test --deps` and `pionc test -p <dep>` see the
#      dev-dependencies of the packages whose tests they compile.
#   8. Production files never reach a dev-dependency under `pionc test` either:
#      not through an alias a test file imported, nor through a package only a
#      dev-dependency depends on.
#   9. A dev-dependency's own `[dev-dependencies]` are never resolved, and a
#      package reached only through a dev edge is never tested by `--deps`.
#  10. Multi-member workspace: m1's dev-dependency never leaks into m2 (m2 -> m1):
#      m2 cannot import it and m2's test binary does not link it.
set -eu
# This suite counts links, test-binary runs, batches and CAS files: run every
# test (the `testres/` cache would serve unchanged pure passes without them).
export PION_NO_TEST_CACHE=1
. "$(dirname -- "$0")/../lib.sh"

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
e2e_seed_ccver "$PION_CACHE_DIR"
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
mkdir -p "$W/core_lib/src" "$W/deep_fix/src" "$W/helper_test_only/src" "$W/app/src" "$W/host/src"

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
deep_fix = { path = "../deep_fix" }

# Never resolved: only dev-dependencies of production-reachable local packages are.
[dev-dependencies]
missing_helper_dev = { path = "../does_not_exist" }
EOF
cat > "$W/helper_test_only/src/lib.pion" <<'EOF'
import "core_lib"
import "deep_fix"

pub fn dev_only_fixture_marker_fn() -> Int {
  core_lib::base() + deep_fix::two()
}
EOF
# Would fail if `--deps` ever tested a package reached only through a dev edge.
cat > "$W/helper_test_only/src/lib_test.pion" <<'EOF'
import "missing_helper_dev"

test "never run" {
  panic("helper_test_only must not be tested")
}
EOF
cat > "$W/deep_fix/pion.toml" <<'EOF'
[package]
name = "deep_fix"
version = "0.1.0"
EOF
printf 'pub fn two() -> Int {\n  2\n}\n' > "$W/deep_fix/src/lib.pion"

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

# --- 8. no leak through an alias imported by a test file or a dev-only transitive
# Leak B: main.pion uses `helper_test_only::` without importing it (main_test.pion does).
sed 's/core_lib::base() + 2/helper_test_only::dev_only_fixture_marker_fn()/' "$TMP/main.pion.bak" > "$W/app/src/main.pion"
grep -q 'helper_test_only::' "$W/app/src/main.pion" || fail "leak B fixture edit"
OUT=$(run_fail "$PIONC" test --json "$W/app")
printf '%s' "$OUT" | grep -q 'main.pion' || fail "leak B: error should point at main.pion: $OUT"
OUT=$(run_fail "$PIONC" lint --json "$W/app")
printf '%s' "$OUT" | grep -q 'main.pion' || fail "leak B (lint): error should point at main.pion: $OUT"
# Leak A: main.pion imports `deep_fix`, a production dependency of the dev-dependency only.
{ printf 'import "deep_fix"\n\n'; sed 's/core_lib::base() + 2/core_lib::base() + deep_fix::two()/' "$TMP/main.pion.bak"; } > "$W/app/src/main.pion"
OUT=$(run_fail "$PIONC" test --json "$W/app")
printf '%s' "$OUT" | grep -q 'E_UNKNOWN_PACKAGE' || fail "leak A: expected E_UNKNOWN_PACKAGE: $OUT"
printf '%s' "$OUT" | grep -q 'deep_fix' || fail "leak A: error should name deep_fix: $OUT"
OUT=$(run_fail "$PIONC" lint --json "$W/app")
printf '%s' "$OUT" | grep -q 'deep_fix' || fail "leak A (lint): $OUT"
cp "$TMP/main.pion.bak" "$W/app/src/main.pion"

# --- 7. add --dev / update / remove, lint, test --deps ------------------------
OUT=$("$PIONC" lint --json "$W/app" 2>&1) || fail "pionc lint app: $OUT"
if printf '%s' "$OUT" | grep -q 'E_UNKNOWN_PACKAGE\|E_DEV_DEPENDENCY_IMPORT'; then fail "lint: $OUT"; fi
OUT=$("$PIONC" test --json --deps "$W/host") || fail "pionc test --deps host: $OUT"
printf '%s' "$OUT" | grep -q '"passed":2' || fail "test --deps host should run app's test too: $OUT"
OUT=$("$PIONC" test --json -p app "$W/host") || fail "pionc test -p app host: $OUT"
printf '%s' "$OUT" | grep -q '"passed":1' || fail "test -p app host should run app's test: $OUT"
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

# --- 10. m2 -> m1 (m1 has the dev-dependency): nothing leaks into m2 ---------
mkdir -p "$WS/members/m2/src"
cat > "$WS/members/m2/pion.toml" <<'EOF'
[package]
name = "m2"
version = "0.1.0"

[dependencies]
m1 = { path = "../m1" }
EOF
cat > "$WS/members/m2/src/lib.pion" <<'EOF'
import "m1"

pub fn m2_unique_marker_fn() -> Int {
  m1::one() + 1
}
EOF
cat > "$WS/members/m2/src/lib_test.pion" <<'EOF'
test "m2 test" {
  if m2_unique_marker_fn() != 2 {
    panic("m2")
  }
}
EOF
rm -rf "$PION_CACHE_DIR/testbin" "$PION_CACHE_DIR/testmeta"
OUT=$("$PIONC" test --json "$WS") || fail "workspace m1+m2 test: $OUT"
printf '%s' "$OUT" | grep -q '"passed":2' || fail "workspace m1+m2 did not pass 2 tests: $OUT"
"$PIONC" lint --json "$WS" >/dev/null 2>&1 || fail "workspace m1+m2 lint: $("$PIONC" lint --json "$WS" 2>&1)"
# Exactly two test binaries (m1, m2); only m1's links fixture::seven, and m2's
# test object neither defines nor references it.
FOUND_M2=0
N_BIN=0
N_SEVEN=0
for B in "$PION_CACHE_DIR"/testbin/*; do
  [ -f "$B" ] || continue
  BSYMS=$(nm "$B" 2>/dev/null) || continue
  case "$B" in
    *.o)
      if printf '%s' "$BSYMS" | grep -q 'T .*m2_unique_marker_fn'; then
        FOUND_M2=1
        if printf '%s' "$BSYMS" | grep -q 'fixture.*seven'; then
          fail "m2's test object references m1's dev-dependency fixture"
        fi
      fi
      ;;
    *)
      [ -x "$B" ] || continue
      N_BIN=$((N_BIN + 1))
      if printf '%s' "$BSYMS" | grep -q 'fixture.*seven'; then N_SEVEN=$((N_SEVEN + 1)); fi
      ;;
  esac
done
[ "$FOUND_M2" = 1 ] || fail "positive control: m2's test object not found in testbin"
[ "$N_BIN" = 2 ] || fail "expected 2 test binaries (m1, m2), found $N_BIN"
[ "$N_SEVEN" = 1 ] || fail "fixture::seven linked into $N_SEVEN test binaries (only m1's may link it)"
cat > "$WS/members/m2/src/lib_test.pion" <<'EOF'
import "fixture"

test "m2 test" {
  if m2_unique_marker_fn() + fixture::seven() != 9 {
    panic("m2")
  }
}
EOF
OUT=$(run_fail "$PIONC" test --json "$WS")
printf '%s' "$OUT" | grep -q 'E_UNKNOWN_PACKAGE' || fail "m2 test file importing m1's dev-dependency: $OUT"
printf '%s' "$OUT" | grep -q 'lib_test.pion' || fail "m2: error should point at its test file: $OUT"

# Restore m2 test and verify m1 (need[m1]==true, built in Phase 1) STILL rejects
# a production file reaching its own dev-dependency (Leak B) on --jobs 1 & 4.
cat > "$WS/members/m2/src/lib_test.pion" <<'EOF'
test "m2 test" {
  if m2_unique_marker_fn() != 2 {
    panic("m2")
  }
}
EOF
cp "$WS/members/m1/src/lib.pion" "$TMP/m1_lib.pion.bak"
printf 'pub fn m1_val() -> Int {\n  fixture::seven()\n}\n' > "$WS/members/m1/src/lib.pion"
for J in 1 4; do
  OUT=$(run_fail "$PIONC" test --jobs "$J" --json "$WS")
  printf '%s' "$OUT" | grep -q 'lib.pion' || fail "m1 prod leak (--jobs $J): error should point at lib.pion: $OUT"
done
cp "$TMP/m1_lib.pion.bak" "$WS/members/m1/src/lib.pion"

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

# --- 11. prod CAS sig hit & incremental prod check reuse (dev-dependencies) ---
RW="$TMP/reuse_ws"
RCAS="$TMP/reuse_cas"
RCOLD="$TMP/reuse_cold"
mkdir -p "$RW/dev_trans/src" "$RW/dev_dep/src" "$RW/base_lib/src" "$RW/big_pkg/src" "$RW/big_pkg2/src" "$RW/big_app/src" "$RCAS" "$RCOLD"
e2e_seed_ccver "$RCAS"
e2e_seed_ccver "$RCOLD"
printf '[package]\nname = "dev_trans"\nversion = "0.1.0"\n' > "$RW/dev_trans/pion.toml"
printf 'pub fn trans_val() -> Int {\n  7\n}\n' > "$RW/dev_trans/src/lib.pion"
printf '[package]\nname = "dev_dep"\nversion = "0.1.0"\n\n[dependencies]\ndev_trans = { path = "../dev_trans" }\n' > "$RW/dev_dep/pion.toml"
printf 'import "dev_trans"\n\npub fn dev_val() -> Int {\n  100 + dev_trans::trans_val()\n}\n' > "$RW/dev_dep/src/lib.pion"
printf '[package]\nname = "base_lib"\nversion = "0.1.0"\n' > "$RW/base_lib/pion.toml"
printf 'pub fn base_val() -> Int {\n  10\n}\n' > "$RW/base_lib/src/lib.pion"
cat > "$RW/big_pkg/pion.toml" <<'EOF'
[package]
name = "big_pkg"
version = "0.1.0"

[dependencies]
base_lib = { path = "../base_lib" }

[dev-dependencies]
dev_dep = { path = "../dev_dep" }
EOF
{
  printf 'import "base_lib"\n\npub fn entry_val() -> Int {\n  base_lib::base_val()'
  for N in 01 02 03 04 05 06 07 08 09 10 11 12 13 14 15 16 17; do
    printf ' + f%s()' "$N"
  done
  printf '\n}\n'
} > "$RW/big_pkg/src/lib.pion"
for N in 01 02 03 04 05 06 07 08 09 10 11 12 13 14 15 16 17; do
  NUM=$(printf '%s' "$N" | sed 's/^0//')
  printf 'import "base_lib"\n\npub fn f%s() -> Int {\n  base_lib::base_val() + %s\n}\n' "$N" "$NUM" > "$RW/big_pkg/src/m${N}.pion"
done
cat > "$RW/big_pkg/src/lib_test.pion" <<'EOF'
import "dev_dep"

test "big_pkg ok" {
  if entry_val() != 333 || dev_dep::dev_val() != 107 {
    panic("big_pkg mismatch")
  }
}
EOF
cat > "$RW/big_pkg2/pion.toml" <<'EOF'
[package]
name = "big_pkg2"
version = "0.1.0"

[dependencies]
base_lib = { path = "../base_lib" }

[dev-dependencies]
dev_dep = { path = "../dev_dep" }
EOF
printf 'import "base_lib"\n\npub fn p2() -> Int {\n  base_lib::base_val()\n}\n' > "$RW/big_pkg2/src/lib.pion"
printf 'import "dev_dep"\n\ntest "big_pkg2 ok" {\n  if p2() + dev_dep::dev_val() != 117 {\n    panic("p2")\n  }\n}\n' > "$RW/big_pkg2/src/lib_test.pion"
cat > "$RW/big_app/pion.toml" <<'EOF'
[package]
name = "big_app"
version = "0.1.0"

[dependencies]
big_pkg = { path = "../big_pkg" }
EOF
printf 'import "big_pkg"\n\nfn main(w : World) -> Unit {\n  io_println(w, big_pkg::entry_val().to_string())\n}\n' > "$RW/big_app/src/main.pion"
cat > "$RW/pion.toml" <<'EOF'
[workspace]
members = ["base_lib", "big_pkg", "big_pkg2", "big_app"]
EOF

# Populate prod .pionsig + .rec via production build (is_lib_only=true for big_pkg)
env -u PION_NO_TEST_CACHE PION_CACHE_DIR="$RCAS" "$PIONC" build -o "$TMP/big_app_bin" "$RW/big_app" >/dev/null || fail "big_app build"
[ "$("$TMP/big_app_bin")" = "333" ] || fail "big_app output"

# Warm test --no-run must HIT prod .pionsig on both serial (--jobs 1) and worker (--jobs 4)
OUT=$(env -u PION_NO_TEST_CACHE PION_CACHE_DIR="$RCAS" PION_CAS_TRACE=1 "$PIONC" test --no-run --jobs 1 -p big_pkg "$RW" 2>&1) || fail "big_pkg test --jobs 1: $OUT"
printf '%s' "$OUT" | grep -q '\[cas\] test-prod=big_pkg HIT key=' || fail "expected test-prod=big_pkg HIT (--jobs 1): $OUT"
rm -rf "$RCAS/testmeta"
OUT=$(env -u PION_NO_TEST_CACHE PION_CACHE_DIR="$RCAS" PION_CAS_TRACE=1 "$PIONC" test --no-run --jobs 4 -p big_pkg -p big_pkg2 "$RW" 2>&1) || fail "big_pkg+2 test --jobs 4: $OUT"
printf '%s' "$OUT" | grep -q '\[cas\] test-prod=big_pkg HIT key=' || fail "expected test-prod=big_pkg HIT (--jobs 4): $OUT"

# Adversarial leaks: direct dev_dep import, Leak A (dev_trans), Leak B (body alias)
# under cold cache AND stale prod .pionsig+.rec cache on --jobs 1 and --jobs 4.
cp "$RW/big_pkg/src/m05.pion" "$TMP/m05.pion.bak"
for CACHE_DIR in "$RCOLD" "$RCAS"; do
  for J in 1 4; do
    printf 'import "base_lib"\nimport "dev_dep"\n\npub fn f05() -> Int {\n  base_lib::base_val() + 5\n}\n' > "$RW/big_pkg/src/m05.pion"
    OUT=$(run_fail env -u PION_NO_TEST_CACHE PION_CACHE_DIR="$CACHE_DIR" "$PIONC" test --jobs "$J" --json -p big_pkg -p big_pkg2 "$RW")
    printf '%s' "$OUT" | grep -q 'E_DEV_DEPENDENCY_IMPORT' || fail "direct dev-dep leak ($CACHE_DIR J=$J): $OUT"
    printf 'import "base_lib"\nimport "dev_trans"\n\npub fn f05() -> Int {\n  dev_trans::trans_val()\n}\n' > "$RW/big_pkg/src/m05.pion"
    OUT=$(run_fail env -u PION_NO_TEST_CACHE PION_CACHE_DIR="$CACHE_DIR" "$PIONC" test --jobs "$J" --json -p big_pkg -p big_pkg2 "$RW")
    printf '%s' "$OUT" | grep -q 'E_UNKNOWN_PACKAGE' || fail "leak A ($CACHE_DIR J=$J): $OUT"
    printf '%s' "$OUT" | grep -q 'dev_trans' || fail "leak A name ($CACHE_DIR J=$J): $OUT"
    printf 'import "base_lib"\n\npub fn f05() -> Int {\n  dev_dep::dev_val()\n}\n' > "$RW/big_pkg/src/m05.pion"
    OUT=$(run_fail env -u PION_NO_TEST_CACHE PION_CACHE_DIR="$CACHE_DIR" "$PIONC" test --jobs "$J" --json -p big_pkg -p big_pkg2 "$RW")
    printf '%s' "$OUT" | grep -q 'm05.pion' || fail "leak B ($CACHE_DIR J=$J): $OUT"
  done
done

# Body-only edit with existing prod .rec uses incremental pkg_check_on (files < 18)
printf 'import "base_lib"\n\npub fn f05() -> Int {\n  base_lib::base_val() + 4 + 1\n}\n' > "$RW/big_pkg/src/m05.pion"
for J in 1 4; do
  rm -rf "$RCAS/testmeta"
  OUT=$(env -u PION_NO_TEST_CACHE PION_CACHE_DIR="$RCAS" PION_CAS_TRACE=1 "$PIONC" test --no-run --jobs "$J" -p big_pkg -p big_pkg2 "$RW" 2>&1) || fail "body edit test (J=$J): $OUT"
  CHECKED=$(printf '%s' "$OUT" | sed -n 's/.*\[cas\] checked=big_pkg files=\([0-9]*\)\/18.*/\1/p' | head -n 1)
  [ -n "$CHECKED" ] && [ "$CHECKED" -lt 18 ] || fail "expected selective prod check <18/18 (J=$J), got '$CHECKED': $OUT"
done
cp "$TMP/m05.pion.bak" "$RW/big_pkg/src/m05.pion"

# *_test.pion add / edit / delete keeps prod .pionsig HIT
printf 'test "extra test" {\n  if f05() != 15 {\n    panic("extra")\n  }\n}\n' > "$RW/big_pkg/src/extra_test.pion"
OUT=$(env -u PION_NO_TEST_CACHE PION_CACHE_DIR="$RCAS" PION_CAS_TRACE=1 "$PIONC" test --json -p big_pkg "$RW" 2>&1) || fail "extra_test add: $OUT"
printf '%s' "$OUT" | grep -q '\[cas\] test-prod=big_pkg HIT key=' || fail "extra_test add missed test-prod HIT: $OUT"
printf '%s' "$OUT" | grep -q '"passed":2' || fail "extra_test add count: $OUT"
printf 'test "extra test" {\n  panic("edited fail")\n}\n' > "$RW/big_pkg/src/extra_test.pion"
OUT=$(run_fail env -u PION_NO_TEST_CACHE PION_CACHE_DIR="$RCAS" PION_CAS_TRACE=1 "$PIONC" test --json -p big_pkg "$RW")
printf '%s' "$OUT" | grep -q '\[cas\] test-prod=big_pkg HIT key=' || fail "extra_test edit missed test-prod HIT: $OUT"
printf '%s' "$OUT" | grep -q '"failed":1' || fail "extra_test edit did not fail: $OUT"
rm -f "$RW/big_pkg/src/extra_test.pion"
OUT=$(env -u PION_NO_TEST_CACHE PION_CACHE_DIR="$RCAS" PION_CAS_TRACE=1 "$PIONC" test --json -p big_pkg "$RW" 2>&1) || fail "extra_test delete: $OUT"
printf '%s' "$OUT" | grep -q '\[cas\] test-prod=big_pkg HIT key=' || fail "extra_test delete missed test-prod HIT: $OUT"
printf '%s' "$OUT" | grep -q '"passed":1' || fail "extra_test delete count: $OUT"

# Inline test "..." in prod file add / edit / delete + cold vs warm parity
{ cat "$TMP/m05.pion.bak"; printf '\ntest "inline prod" {\n  if f05() != 15 {\n    panic("inline")\n  }\n}\n'; } > "$RW/big_pkg/src/m05.pion"
WARM_OUT=$(env -u PION_NO_TEST_CACHE PION_CACHE_DIR="$RCAS" "$PIONC" test --json -p big_pkg "$RW") || fail "inline prod warm: $WARM_OUT"
COLD_OUT=$(PION_TEST_CACHE=0 PION_NO_TEST_CACHE=1 PION_CACHE_DIR="$RCOLD" "$PIONC" test --json -p big_pkg "$RW") || fail "inline prod cold: $COLD_OUT"
printf '%s' "$WARM_OUT" | grep -q '"passed":2' || fail "inline prod warm count: $WARM_OUT"
printf '%s' "$COLD_OUT" | grep -q '"passed":2' || fail "inline prod cold count: $COLD_OUT"
{ cat "$TMP/m05.pion.bak"; printf '\ntest "inline prod" {\n  panic("inline fail")\n}\n'; } > "$RW/big_pkg/src/m05.pion"
OUT=$(run_fail env -u PION_NO_TEST_CACHE PION_CACHE_DIR="$RCAS" "$PIONC" test --json -p big_pkg "$RW")
printf '%s' "$OUT" | grep -q '"failed":1' || fail "inline prod edit did not fail: $OUT"
cp "$TMP/m05.pion.bak" "$RW/big_pkg/src/m05.pion"
OUT=$(env -u PION_NO_TEST_CACHE PION_CACHE_DIR="$RCAS" "$PIONC" test --json -p big_pkg "$RW") || fail "inline prod delete: $OUT"
printf '%s' "$OUT" | grep -q '"passed":1' || fail "inline prod delete count: $OUT"

# Canonical @pion-absent checks: unrelated name stays HIT, matching canonical
# name fails closed, and upstream private fn shadowing fails cold & warm with
# E_PRIVATE_SYMBOL.
rm -rf "$RCAS/testmeta"
HIT_PFX=$(env -u PION_NO_TEST_CACHE PION_CACHE_DIR="$RCAS" PION_CAS_TRACE=1 "$PIONC" test --no-run --jobs 1 -p big_pkg "$RW" 2>&1 | sed -n 's/.*\[cas\] test-prod=big_pkg HIT key=\([0-9a-z_]*\).*/\1/p' | head -n 1)
[ -n "$HIT_PFX" ] || fail "failed to capture test-prod HIT prefix"
HIT_SIG=$(ls "$RCAS/sig/${HIT_PFX}"*.pionsig 2>/dev/null | head -n 1)
[ -f "$HIT_SIG" ] || fail "missing prod .pionsig for prefix $HIT_PFX"
HIT_KEY=$(basename "$HIT_SIG" .pionsig)
HIT_STUB="$RCAS/sig/${HIT_KEY}.pionstub"
[ -f "$HIT_STUB" ] || fail "missing prod .pionstub for $HIT_KEY"
BASE_SIG=$(grep -l '^pkg base_lib' "$RCAS/sig/"*.pionsig 2>/dev/null | head -n 1)
[ -f "$BASE_SIG" ] || fail "missing base_lib .pionsig"
BASE_CANON=$(sed -n 's/^pkg //p' "$BASE_SIG" | head -n 1)
[ -n "$BASE_CANON" ] || fail "missing base_lib canonical pkg name"
cp "$HIT_SIG" "$TMP/hit_sig.bak"
cp "$HIT_STUB" "$TMP/hit_stub.bak"
printf '\n// @pion-absent %s:a:no_such_sym\n' "$BASE_CANON" >> "$HIT_SIG"
rm -rf "$RCAS/testmeta"
OUT=$(env -u PION_NO_TEST_CACHE PION_CACHE_DIR="$RCAS" PION_CAS_TRACE=1 "$PIONC" test --no-run --jobs 1 -p big_pkg "$RW" 2>&1) || fail "unrelated absent check: $OUT"
printf '%s' "$OUT" | grep -q '\[cas\] test-prod=big_pkg HIT key=' || fail "unrelated @pion-absent should still HIT: $OUT"
cp "$TMP/hit_sig.bak" "$HIT_SIG"
printf '\n// @pion-absent %s:a:base_val\n' "$BASE_CANON" >> "$HIT_SIG"
rm -rf "$RCAS/testmeta"
OUT=$(env -u PION_NO_TEST_CACHE PION_CACHE_DIR="$RCAS" PION_CAS_TRACE=1 "$PIONC" test --no-run --jobs 1 -p big_pkg "$RW" 2>&1) || fail "matching absent check: $OUT"
if printf '%s' "$OUT" | grep -q '\[cas\] test-prod=big_pkg HIT key='; then
  fail "matching canonical @pion-absent MUST NOT HIT: $OUT"
fi
cp "$TMP/hit_sig.bak" "$HIT_SIG"
cp "$RW/base_lib/src/lib.pion" "$TMP/base_lib.pion.bak"
# Real compiler-generated @pion-absent via Local alias shadow: m04 imports
# base_lib as Local, m05 defines struct Local + Local::fallback(), yielding
# `// @pion-absent base_lib__<hash>:a:fallback`. Adding private `fn fallback()`
# upstream MUST fail cold & warm with E_PRIVATE_SYMBOL (including when the
# trailing 3 bytes of .pionsig are truncated so no trailing LF remains).
cp "$RW/big_pkg/src/m04.pion" "$TMP/m04.pion.bak"
printf 'pub fn base_val() -> Int {\n  10\n}\n' > "$RW/base_lib/src/lib.pion"
for P in 1 2 3 4; do
  printf 'pub fn pad%s() -> Int { %s }\n' "$P" "$P" >> "$RW/base_lib/src/lib.pion"
done
printf 'import "base_lib" as Local\npub fn f04() -> Int { 14 }\n' > "$RW/big_pkg/src/m04.pion"
printf 'pub struct Local { x : Int }\npub fn Local::fallback() -> Int { 5 }\npub fn f05() -> Int { Local::base_val() + Local::fallback() }\n' > "$RW/big_pkg/src/m05.pion"
env -u PION_NO_TEST_CACHE PION_CACHE_DIR="$RCAS" "$PIONC" build -o "$TMP/big_app_bin" "$RW/big_app" >/dev/null || fail "big_app build with Local alias"
ABS_SIG=$(grep -l '^pkg big_pkg__' "$RCAS/sig/"*.pionsig 2>/dev/null | xargs grep -l "@pion-absent ${BASE_CANON}:a:fallback" 2>/dev/null | head -n 1)
[ -f "$ABS_SIG" ] || fail "expected real @pion-absent ${BASE_CANON}:a:fallback in big_pkg .pionsig"
cp "$ABS_SIG" "$TMP/abs_sig.bak"
printf 'fn fallback() -> Int { 8 }\n' >> "$RW/base_lib/src/lib.pion"
for CACHE_DIR in "$RCAS" "$RCOLD"; do
  for J in 1 4; do
    rm -rf "$CACHE_DIR/testmeta"
    OUT=$(run_fail env -u PION_NO_TEST_CACHE PION_CACHE_DIR="$CACHE_DIR" PION_CAS_TRACE=1 "$PIONC" test --no-run --jobs "$J" -p big_pkg "$RW")
    printf '%s' "$OUT" | grep -q 'E_PRIVATE_SYMBOL' || fail "real @pion-absent ($CACHE_DIR J=$J) expected E_PRIVATE_SYMBOL: $OUT"
    if printf '%s' "$OUT" | grep -q '\[cas\] test-prod=big_pkg HIT key='; then
      fail "real @pion-absent ($CACHE_DIR J=$J) MUST NOT HIT: $OUT"
    fi
  done
done
# Truncate last 3 bytes (no trailing newline) from ABS_SIG: must not HIT and must report E_PRIVATE_SYMBOL
python3 -c 'import pathlib, sys; p = pathlib.Path(sys.argv[1]); b = p.read_bytes(); p.write_bytes(b[:-3])' "$ABS_SIG"
for J in 1 4; do
  rm -rf "$RCAS/testmeta"
  OUT=$(run_fail env -u PION_NO_TEST_CACHE PION_CACHE_DIR="$RCAS" PION_CAS_TRACE=1 "$PIONC" test --no-run --jobs "$J" -p big_pkg "$RW")
  printf '%s' "$OUT" | grep -q 'E_PRIVATE_SYMBOL' || fail "truncated trailing-3B @pion-absent (J=$J) expected E_PRIVATE_SYMBOL: $OUT"
  if printf '%s' "$OUT" | grep -q '\[cas\] test-prod=big_pkg HIT key='; then
    fail "truncated trailing-3B @pion-absent (J=$J) MUST NOT HIT: $OUT"
  fi
done
cp "$TMP/abs_sig.bak" "$ABS_SIG"
cp "$TMP/base_lib.pion.bak" "$RW/base_lib/src/lib.pion"
cp "$TMP/m04.pion.bak" "$RW/big_pkg/src/m04.pion"
cp "$TMP/m05.pion.bak" "$RW/big_pkg/src/m05.pion"

# Corrupt / forged cache entries MUST fail closed on BOTH serial (--jobs 1) and
# parallel (--jobs 4) paths, whether m05.pion steals dev_dep::dev_val() or is
# unmodified (0 changed files in prod .rec must never yield files=0/18).
rm -rf "$RCAS/testmeta"
OUT=$(env -u PION_NO_TEST_CACHE PION_CACHE_DIR="$RCAS" PION_CAS_TRACE=1 "$PIONC" test --no-run --jobs 1 -p big_pkg "$RW" 2>&1) || fail "restore clean hit: $OUT"
printf 'import "base_lib"\n\npub fn f05() -> Int {\n  dev_dep::dev_val()\n}\n' > "$RW/big_pkg/src/m05.pion"
LEAK_KEY=$(run_fail env -u PION_NO_TEST_CACHE PION_CACHE_DIR="$RCAS" PION_CAS_TRACE=1 "$PIONC" test --no-run --jobs 1 -p big_pkg "$RW" | sed -n 's/.*\[cas\] test-prod=big_pkg MISS key=\([0-9a-z_]*\).*/\1/p' | head -n 1)
[ "${#LEAK_KEY}" -ge 64 ] || fail "failed to capture LEAK_KEY, got '$LEAK_KEY'"
cp "$TMP/m05.pion.bak" "$RW/big_pkg/src/m05.pion"
write_bad_sig() {
  case "$1" in
    trunc11)
      printf 'pionsig v1\n' > "$2/sig/$3.pionsig"
      ;;
    wrong_pkg)
      printf 'pionsig v1\npkg other__00000000\n' > "$2/sig/$3.pionsig"
      printf 'pub fn x() -> Int { 1 }\n' > "$2/sig/$3.pionstub"
      ;;
    zero_byte)
      : > "$2/sig/$3.pionsig"
      printf 'pub fn x() -> Int { 1 }\n' > "$2/sig/$3.pionstub"
      ;;
    symlink)
      ln -s "$TMP/hit_sig.bak" "$2/sig/$3.pionsig"
      cp "$TMP/hit_stub.bak" "$2/sig/$3.pionstub"
      ;;
    orphan_sig)
      cp "$TMP/hit_sig.bak" "$2/sig/$3.pionsig"
      cp "$TMP/hit_stub.bak" "$2/sig/$3.pionstub"
      ;;
  esac
}
for CASE in trunc11 wrong_pkg zero_byte symlink orphan_sig; do
  BAD_CAS="$TMP/bad_${CASE}"
  rm -rf "$BAD_CAS"
  cp -R "$RCAS" "$BAD_CAS"
  rm -f "$BAD_CAS/sig/${LEAK_KEY}"* "$BAD_CAS/obj/${LEAK_KEY}"*
  write_bad_sig "$CASE" "$BAD_CAS" "$LEAK_KEY"
  printf 'import "base_lib"\n\npub fn f05() -> Int {\n  dev_dep::dev_val()\n}\n' > "$RW/big_pkg/src/m05.pion"
  for J in 1 4; do
    rm -rf "$BAD_CAS/testmeta"
    OUT=$(run_fail env -u PION_NO_TEST_CACHE PION_CACHE_DIR="$BAD_CAS" PION_CAS_TRACE=1 "$PIONC" test --jobs "$J" --json -p big_pkg -p big_pkg2 "$RW")
    printf '%s' "$OUT" | grep -q 'm05.pion' || fail "bad cache $CASE (leak J=$J) missed m05.pion error: $OUT"
    if printf '%s' "$OUT" | grep -q '\[cas\] test-prod=big_pkg HIT'; then
      fail "bad cache $CASE (leak J=$J) MUST NOT HIT: $OUT"
    fi
    if printf '%s' "$OUT" | grep -q 'files=0/18'; then
      fail "bad cache $CASE (leak J=$J) MUST NOT skip files=0/18: $OUT"
    fi
  done
  cp "$TMP/m05.pion.bak" "$RW/big_pkg/src/m05.pion"
  rm -f "$BAD_CAS/sig/${HIT_KEY}"* "$BAD_CAS/obj/${HIT_KEY}"*
  write_bad_sig "$CASE" "$BAD_CAS" "$HIT_KEY"
  for J in 1 4; do
    rm -rf "$BAD_CAS/testmeta"
    OUT=$(env -u PION_NO_TEST_CACHE PION_CACHE_DIR="$BAD_CAS" PION_CAS_TRACE=1 "$PIONC" test --no-run --jobs "$J" -p big_pkg -p big_pkg2 "$RW" 2>&1) || fail "bad cache $CASE (clean J=$J): $OUT"
    if printf '%s' "$OUT" | grep -q '\[cas\] test-prod=big_pkg HIT'; then
      fail "bad cache $CASE (clean J=$J) MUST NOT HIT: $OUT"
    fi
    if printf '%s' "$OUT" | grep -q 'files=0/18'; then
      fail "bad cache $CASE (clean J=$J) MUST NOT skip files=0/18: $OUT"
    fi
  done
done

# Prod fn signature change & cross-pkg dep .pionsig change
printf 'import "base_lib"\n\npub fn f05(x : Int) -> Int {\n  base_lib::base_val() + x\n}\n' > "$RW/big_pkg/src/m05.pion"
OUT=$(run_fail env -u PION_NO_TEST_CACHE PION_CACHE_DIR="$RCAS" "$PIONC" test --json -p big_pkg "$RW")
printf '%s' "$OUT" | grep -q 'f05' || fail "prod sig change should fail caller: $OUT"
cp "$TMP/m05.pion.bak" "$RW/big_pkg/src/m05.pion"

printf 'pub fn base_val(x : Int) -> Int {\n  10 + x\n}\n' > "$RW/base_lib/src/lib.pion"
OUT=$(run_fail env -u PION_NO_TEST_CACHE PION_CACHE_DIR="$RCAS" "$PIONC" test --json -p big_pkg "$RW")
printf '%s' "$OUT" | grep -q 'base_val' || fail "cross-pkg dep sig change should fail: $OUT"
cp "$TMP/base_lib.pion.bak" "$RW/base_lib/src/lib.pion"

echo "p_dev_dependencies: OK"
