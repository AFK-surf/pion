#!/bin/sh
# E2E: `pionc check --include-tests` (SPEC.md §5).
# Verifies:
#   1. Without it, `check` reports how many `*_test.pion` files it did not check
#      (`unchecked_test_files`, plus a stderr note unless `--json`) and its
#      diagnostics are unchanged.
#   2. With it, every selected local package's test files are checked as
#      `pionc test` compiles them: their errors are reported, they may import the
#      package's `[dev-dependencies]` (production files still may not).
#   3. Cold and warm runs, and `--jobs 1` / `--jobs 4`, print the same bytes; a
#      clean test view is remembered (`[cas-check] tests ... HIT`).
#   4. `--package` / `--exclude` select whose tests are checked; a package whose
#      production files fail is reported without its tests.
#   5. `--fix --include-tests` applies machine edits in test files; `--fix` alone
#      leaves them alone.
#   6. A manifest-less directory target checks its `*_test.pion` files too.
#   7. A `#derive(Eq, Show)` with no `import` in a package whose `pion.toml`
#      depends on `fmt` (code written on a compiler that ignored `Show`) gets
#      a `"machine"` edit importing it, and `--fix` leaves it checking clean.
#   8. `--fix` applies only `"machine"` edits: a file whose diagnostics carry
#      only `"maybe"` ones (a guessed derive name, a rename that does not
#      compile, an import whose `pion.toml` line is missing, placeholder match
#      arms) stays byte for byte, exit 1, and the edit is still in the output.
#   9. A derive name to remove (`Clone`) gets a fix-it and no edit, whatever
#      the layout: a `#[derive(Clone)` missing its `]` (the parser recovers up
#      to the next `]`, lines below) and `true#derive(Clone)pub struct` (a
#      removal would glue `truepub`): `--fix` leaves each file byte for byte,
#      exit 1.
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*|[A-Za-z]:/*) ;;
  *) PIONC="$(pwd)/$PIONC" ;;
esac
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export PION_CACHE_DIR="$TMP/cas"
export PION_REGISTRY=off
mkdir -p "$PION_CACHE_DIR"

fail() { echo "FAIL: $*" >&2; exit 1; }
has() { case "$1" in *"$2"*) ;; *) fail "expected \`$2\` in: $1" ;; esac; }
hasnt() { case "$1" in *"$2"*) fail "unexpected \`$2\` in: $1" ;; *) ;; esac; }
# run <want rc> <cmd...>: stdout into $OUT, stderr into $ERR.
run() {
  want=$1
  shift
  set +e
  OUT=$("$@" 2>"$TMP/err")
  ec=$?
  set -e
  ERR=$(cat "$TMP/err")
  [ "$ec" = "$want" ] || fail "exit $ec (want $want): $* -> $OUT $ERR"
}

W="$TMP/w"
mkdir -p "$W/app/src" "$W/util" "$W/fixtures"
printf '[workspace]\nmembers = ["app", "util"]\n' > "$W/pion.toml"
printf '[package]\nname = "fixtures"\n' > "$W/fixtures/pion.toml"
printf 'pub fn sample() -> Int {\n  21\n}\n' > "$W/fixtures/lib.pion"
printf '[package]\nname = "util"\n' > "$W/util/pion.toml"
printf 'pub fn twice(x : Int) -> Int {\n  x * 2\n}\n' > "$W/util/lib.pion"
printf 'test "twice" {\n  debug_assert(twice(2) == 4)\n}\n' > "$W/util/lib_test.pion"
printf '[package]\nname = "app"\n\n[dependencies]\nutil = { path = "../util" }\n\n[dev-dependencies]\nfixtures = { path = "../fixtures" }\n' > "$W/app/pion.toml"
printf 'import "util"\n\npub fn run() -> Int {\n  util::twice(1)\n}\n' > "$W/app/src/main.pion"
printf 'import "fixtures"\n\ntest "run" {\n  let n : String = run()\n  debug_assert(fixtures::sample() == 21)\n}\n' > "$W/app/src/main_test.pion"
cd "$W"

# 1. Not checked by default: counted, production result unchanged.
run 0 "$PIONC" check
[ "$OUT" = '{"ok":true,"diagnostics":[],"unchecked_test_files":2}' ] || fail "default check: $OUT"
has "$ERR" "note: 2 *_test.pion file(s) not checked"
run 0 "$PIONC" check --json
[ "$OUT" = '{"ok":true,"diagnostics":[],"unchecked_test_files":2}' ] || fail "default check --json: $OUT"
[ -z "$ERR" ] || fail "--json prints a note: $ERR"

# 2. Checked: the test file's error, with its dev-dependency resolved.
run 1 "$PIONC" check --include-tests
COLD=$OUT
has "$COLD" 'main_test.pion","line":4'
has "$COLD" '"code":"E_TYPE_MISMATCH"'
hasnt "$COLD" 'fixtures::sample'
hasnt "$COLD" unchecked_test_files
# 3. Warm and --jobs give the same bytes.
run 1 "$PIONC" check --include-tests
[ "$OUT" = "$COLD" ] || fail "cold/warm differ: $COLD // $OUT"
run 1 "$PIONC" check --include-tests --jobs 1
[ "$OUT" = "$COLD" ] || fail "--jobs 1 differs: $OUT"
run 1 "$PIONC" check --include-tests --jobs 4
[ "$OUT" = "$COLD" ] || fail "--jobs 4 differs: $OUT"

# 4. Selection: util alone is clean; excluding app is clean.
run 0 "$PIONC" check --include-tests -p util
[ "$OUT" = '{"ok":true,"diagnostics":[]}' ] || fail "-p util: $OUT"
run 0 "$PIONC" check --include-tests --exclude app
[ "$OUT" = '{"ok":true,"diagnostics":[]}' ] || fail "--exclude app: $OUT"
run 0 "$PIONC" check -p util
[ "$OUT" = '{"ok":true,"diagnostics":[],"unchecked_test_files":1}' ] || fail "-p util default: $OUT"

# 2./4. A production file still cannot import the dev-dependency; the package's
# tests are not checked while its production files fail.
printf 'import "fixtures"\n\npub fn other() -> Int {\n  fixtures::sample()\n}\n' > app/src/other.pion
run 1 "$PIONC" check --include-tests
has "$OUT" 'other.pion"'
has "$OUT" E_UNKNOWN_PACKAGE
hasnt "$OUT" main_test.pion
rm app/src/other.pion

# 5. --fix reaches test files only with --include-tests.
printf 'import "fixtures"\n\ntest "run" {\n  let n : Int = run()\n  debug_assert(@fixtures.sample() == n)\n}\n' > app/src/main_test.pion
run 0 "$PIONC" check --fix
grep -q '@fixtures.sample' app/src/main_test.pion || fail "--fix edited a test file"
run 0 "$PIONC" check --fix --include-tests
has "$OUT" '"fixed":1'
grep -q 'fixtures::sample()' app/src/main_test.pion || fail "--fix --include-tests: $(cat app/src/main_test.pion)"

# 3. A clean test view is remembered.
run 0 "$PIONC" check --include-tests
[ "$OUT" = '{"ok":true,"diagnostics":[]}' ] || fail "clean: $OUT"
run 0 env PION_TRACE_CAS=1 "$PIONC" check --include-tests
has "$ERR" "[cas-check] tests pkg=app HIT"
has "$ERR" "[cas-check] tests pkg=util HIT"
hasnt "$ERR" "tests pkg=fixtures"

# 6. Manifest-less directory.
D="$TMP/bare"
mkdir -p "$D"
printf 'pub fn one() -> Int {\n  1\n}\n' > "$D/one.pion"
printf 'test "one" {\n  let s : String = one()\n}\n' > "$D/one_test.pion"
run 0 "$PIONC" check "$D"
[ "$OUT" = '{"ok":true,"diagnostics":[],"unchecked_test_files":1}' ] || fail "bare default: $OUT"
run 1 "$PIONC" check --include-tests "$D"
has "$OUT" 'one_test.pion","line":2'

# 7. E_DERIVE_NO_PROVIDER's import edit, through a real pion.toml.
DV="$TMP/derived"
mkdir -p "$DV"
printf '[package]\nname = "derived"\n\n[dependencies]\nfmt = { std = true }\n' > "$DV/pion.toml"
printf '#derive(Eq, Show)\npub struct Row {\n  name : String,\n  n : Int,\n}\n' > "$DV/row.pion"
cd "$DV"
run 1 "$PIONC" check --json
has "$OUT" '"code":"E_DERIVE_NO_PROVIDER"'
has "$OUT" '"replacement":"import \"fmt\"\n\n","applicability":"machine"'
run 0 "$PIONC" check --fix
has "$OUT" '"fixed":1'
run 0 "$PIONC" check --json
[ "$OUT" = '{"ok":true,"diagnostics":[]}' ] || fail "derived after --fix: $OUT"
head -1 row.pion | grep -qx 'import "fmt"' || fail "derived: $(cat row.pion)"

# 8. `--fix` never applies a `"maybe"` edit.
MB="$TMP/maybe"
mkdir -p "$MB"
printf '[package]\nname = "maybe"\n' > "$MB/pion.toml"
cd "$MB"
for src in \
  '#derive(Neq)\nstruct S { x : Int }\n' \
  'struct T { x : Int }\n\n#derive(PartialEq)\nstruct S { t : T }\n' \
  '#derive(Show)\npub struct S {}\n' \
  'enum E {\n  A\n  B\n}\n\npub fn f(e : E) -> Int {\n  match e {\n    A => 1\n  }\n}\n'; do
  printf "$src" > lib.pion
  cp lib.pion "$TMP/maybe.orig"
  run 1 "$PIONC" check --fix --json
  has "$OUT" '"fixed":0'
  has "$OUT" '"applicability":"maybe"'
  hasnt "$OUT" '"applicability":"machine"'
  cmp -s lib.pion "$TMP/maybe.orig" || fail "--fix applied a maybe edit: $(cat lib.pion)"
done

# 9. No edit removes a derive name.
for src in \
  '#[derive(Clone)\npub fn answer() -> Int { 42 }\n#[derive(Eq)]\npub struct S { x : Int }\n' \
  'let a : Bool = true#derive(Clone)pub struct S { x : Int }\n'; do
  printf "$src" > lib.pion
  cp lib.pion "$TMP/remove.orig"
  run 1 "$PIONC" check --fix --json
  has "$OUT" '"fixed":0'
  has "$OUT" 'remove `Clone`'
  hasnt "$OUT" '"edits"'
  cmp -s lib.pion "$TMP/remove.orig" || fail "--fix removed a derive name: $(cat lib.pion)"
done

echo "PASS: check_include_tests"
