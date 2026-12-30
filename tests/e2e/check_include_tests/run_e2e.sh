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
#      production files fail is reported without its tests, and `check` and
#      `audit` say that the tests were left out.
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
#      the layout: `true#derive(Clone)pub struct` (a removal would glue
#      `truepub`). A `#[derive(Clone)` missing its `]` is told that alone. `--fix`
#      leaves each file byte for byte, exit 1.
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*|[A-Za-z]:/*) ;;
  *) PIONC="$(pwd)/$PIONC" ;;
esac
TMP="$(cd "$(mktemp -d)" && pwd -P)"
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
has "$OUT" '"unchecked_test_files":1}'
has "$ERR" "note: 1 *_test.pion file(s) not checked, since the sources"
run 1 "$PIONC" audit --include-tests --json app
has "$OUT" '"tests_skipped":[{"name":"app","files":["'
has "$OUT" 'main_test.pion"]}]}'
run 1 "$PIONC" audit --include-tests app
has "$ERR" "note: app: 1 *_test.pion file(s) not checked"
run 1 "$PIONC" audit --json app
hasnt "$OUT" tests_skipped
rm app/src/other.pion
# With clean sources the audit reports the test's own error.
run 1 "$PIONC" audit --include-tests --json app
has "$OUT" main_test.pion
hasnt "$OUT" tests_skipped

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
printf 'pub fn two() -> Int {\n  "2"\n}\n' > "$D/two.pion"
run 1 "$PIONC" check --include-tests "$D"
has "$OUT" '"unchecked_test_files":1}'
run 1 "$PIONC" audit --include-tests --json "$D"
has "$OUT" '"tests_skipped":[{'
has "$OUT" 'one_test.pion"]}]}'
rm "$D/two.pion"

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
  '#[derive(Clone)]\npub struct S { x : Int }\n' \
  'let a : Bool = true#derive(Clone)pub struct S { x : Int }\n'; do
  printf "$src" > lib.pion
  cp lib.pion "$TMP/remove.orig"
  run 1 "$PIONC" check --fix --json
  has "$OUT" '"fixed":0'
  has "$OUT" 'remove `Clone`'
  hasnt "$OUT" '"edits"'
  cmp -s lib.pion "$TMP/remove.orig" || fail "--fix removed a derive name: $(cat lib.pion)"
done
printf '#[derive(Clone)\npub fn answer() -> Int { 42 }\n#[derive(Eq)]\npub struct S { x : Int }\n' > lib.pion
cp lib.pion "$TMP/remove.orig"
run 1 "$PIONC" check --fix --json
has "$OUT" '"fixed":0'
has "$OUT" '"message":"expected `]` to close the `[` on line 1, found `pub`"'
hasnt "$OUT" 'Clone'
hasnt "$OUT" '"applicability":"machine"'
cmp -s lib.pion "$TMP/remove.orig" || fail "--fix changed an attribute without its \`]\`: $(cat lib.pion)"

# 10. Bare non-Send locks. Only the inner pair can change on round one.
# Keep the test view separate so it also exercises --include-tests.
MX="$TMP/mutex"
mkdir -p "$MX"
cd "$MX"
printf '[package]\nname = "mx"\n' > pion.toml
cat > main.pion <<'EOF'
val struct Count { n : Int }

pub fn main(world : World) -> Int {
  let a = Mutex::new([1])
  let b = Mutex::new([2])
  let va = a.lock() // outer
  let vb = b.lock()
  vb.push(va.length())
  b.unlock()
  a.unlock() // done
  let u = a.lock()
  u.push(2)
  a.unlock([u.length(), 9])
  let p = a.lock()
  let mut x = p[0]
  a.unlock()
  x += 1
  let q = b.lock()
  let mut y = q.length()
  y += 1
  b.unlock()
  let s = a.lock()
  let row = Count::{ n: s[1] }
  a.unlock()
  let t = b.lock()
  let snapshot = t.to_imm()
  b.unlock()
  let _ = a.lock()
  let zero : Option[Int] = None
  a.unlock()
  let mut total = 0
  while total == 0 {
    if x > 0 {
      match zero {
        None => {
          let w = a.lock()
          total += w.length()
          w.pop()
          a.unlock()
        }
        Some(n) => { total += n }
      }
    }
  }
  io_println(world, (x + y + row.n + snapshot[1] + total).to_string())
  0
}
EOF
cat > "$TMP/manual.pion" <<'EOF'
pub fn main(world : World) -> Int {
  let a = Mutex::new([1])
  let b = Mutex::new([2])
  a.with_lock(fn(va) { b.with_lock(fn(vb) { vb.push(va.length()) }) })
  a.update(fn(u) { u.push(2); [u.length(), 9] })
  let x = a.with_lock(fn(p) { p[0] }) + 1
  let y = b.with_lock(fn(q) { q.length() + 1 })
  let row = a.with_lock(fn(s) { s[1] })
  let snapshot = b.with_lock(fn(t) { t.to_imm() })
  let total = a.with_lock(fn(w) { let n = w.length(); w.pop(); n })
  io_println(world, (x + y + row + snapshot[1] + total).to_string())
  0
}
EOF
printf 'test "pair" {\r\n  let m = Mutex::new([1])\r\n  let v = m.lock()\r\n  v.push(2)\r\n  m.unlock(v) // keep\r\n}' > main_test.pion
cp main_test.pion "$TMP/orig"
run 0 "$PIONC" check --fix --json
has "$OUT" '"fixed":19'
cmp main_test.pion "$TMP/orig"
grep -q 'a.with_lock(fn(va) { // outer' main.pion || fail "lost opening comment"
grep -q '}) // done' main.pion || fail "lost closing comment"
run 0 "$PIONC" check --fix --include-tests --json
has "$OUT" '"fixed":2'
printf 'test "pair" {\r\n  let m = Mutex::new([1])\r\n  m.update(fn(v) {\r\n  v.push(2)\r\n  v\r\n  }) // keep\r\n}' > "$TMP/want"
cmp main_test.pion "$TMP/want"
cp main.pion "$TMP/fixed"
run 0 "$PIONC" check --include-tests --json
run 0 "$PIONC" check --fix --include-tests --json
has "$OUT" '"fixed":0'
cmp main.pion "$TMP/fixed"
cmp main_test.pion "$TMP/want"
run 0 "$PIONC" lint --json
has "$OUT" '"diagnostics":[]'
run 0 "$PIONC" run "$TMP/manual.pion"
[ "$OUT" = 18 ] || fail "manual mutex result: $OUT"
manual=$OUT
run 0 "$PIONC" run main.pion
[ "$OUT" = "$manual" ] || fail "fixed mutex result: $OUT"
echo "mutex: 9 pairs, 19 edits + 2 test edits, repeat 0, lint clean, run = manual = $OUT"

# 11. Independent refusals. A parse error or a type error in one case
# must not mask a mistaken edit in another.
rm main_test.pion
for body in \
  'let v = m.lock()\nreturn\nm.unlock()' \
  'while true {\nlet v = m.lock()\nbreak\nm.unlock()\n}' \
  'while true {\nlet v = m.lock()\ncontinue\nm.unlock()\n}' \
  'let v = m.lock()\nlet x = v[0]\nlet y = v.length()\nm.unlock()\nignore((x, y))' \
  'let v = m.lock()\nlet x = v.copy()\nm.unlock()\nignore(x)' \
  'let v = m.lock()\nv.push(1)\nm.unlock()\nignore(v)' \
  'let mut v = m.lock()\nv = [1]\nm.unlock()' \
  'let mut a = m\nlet v = a.lock()\na = b\na.unlock()' \
  'let v = m.lock()\nlet w = b.lock()\nw.push(2)\nm.unlock()\nb.unlock()' \
  'let v = m.lock()\nlet w = m.lock()\nw.push(2)\nm.unlock()\nm.unlock()' \
  'let mut x = [0]\nlet v = m.lock()\nx = v\nm.unlock()' \
  'let v = m.lock()\nv.push(p)\nm.unlock()' \
  'true; let v = m.lock()\nv.push(1)\nm.unlock()' \
  'let v = m.lock()\nm.unlock()' \
  'let v = m.lock()\nv.push(1)' \
  'let v = m.lock()\nv.push(1)\nm.unlock()\n}\nfn bad() -> Unit {\n(1 2)'; do
  printf 'pub fn f(m : Mutex[Array[Int]], b : Mutex[Array[Int]], mut p : Int) -> Unit {\n%b\n}\n' "$body" > main.pion
  cp main.pion "$TMP/orig"
  run 1 "$PIONC" check --fix --json
  has "$OUT" '"fixed":0'
  has "$OUT" E_NOT_SEND
  hasnt "$OUT" '"applicability":"machine"'
  cmp main.pion "$TMP/orig"
done
printf 'pub fn f(m : Mutex[Array[Int]], r : Option[Int]) -> Option[Int] {\nlet v = m.lock()\nv.push(r?)\nm.unlock()\nr\n}\n' > main.pion
printf 'pub fn g(m : Mutex[(Array[Int], Int)]) -> Unit {\nlet (v, n) = m.lock()\nv.push(n)\nm.unlock()\n}\n' >> main.pion
cp main.pion "$TMP/orig"
run 1 "$PIONC" check --fix --json
has "$OUT" '"fixed":0'
has "$OUT" E_NOT_SEND
cmp main.pion "$TMP/orig"
echo "mutex: 18 refusals, exit 1, zero edits, unchanged bytes"

# 12. Another file's lock can be fixed even when an unannotated None
# needs a type from outside the proposed callback. Both call a sibling.
printf 'fn take(x : Option[Int]) -> Int { x.unwrap_or(0) }\n' > helper.pion
printf 'pub fn skip(m : Mutex[Array[Int]]) -> Int {\nlet v = m.lock()\nlet x = None\nm.unlock()\ntake(x)\n}\n' > main.pion
printf 'pub fn good(m : Mutex[Array[Int]]) -> Unit {\nlet v = m.lock()\nv.push(take(None))\nm.unlock()\n}\n' > good.pion
cp main.pion "$TMP/orig"
run 1 "$PIONC" check --fix --json
has "$OUT" '"fixed":2'
has "$OUT" E_NOT_SEND
cmp main.pion "$TMP/orig"
grep -q 'm.with_lock(fn(v) {' good.pion || fail "sibling lock skipped"
run 1 "$PIONC" check --fix --json
has "$OUT" '"fixed":0'
cmp main.pion "$TMP/orig"
echo "mutex: package preflight preserved untyped None and fixed sibling"

# 13. The lock is the only machine fix in a file with two unrelated
# E_NOT_SEND errors. Preserve the global and the suggested local wrapper.
rm helper.pion good.pion
cat > main.pion <<'EOF'
let G : Array[Int] = []
pub fn main(w : World) -> Int {
  let local : Array[Int] = [1]
  scope(w, fn(s : Scope) -> Unit {
    spawn(s, fn() -> Unit { G.push(1) })
    spawn(s, fn() -> Unit { local.push(2) })
  })
  let m = Mutex::new([1])
  let v = m.lock()
  v.push(3)
  m.unlock()
  0
}
EOF
sed -e 's/let v = m\.lock()/m.with_lock(fn(v) {/' -e 's/m\.unlock()/})/' main.pion > "$TMP/want"
run 1 "$PIONC" check --fix --json
has "$OUT" '"fixed":2'
has "$OUT" 'cannot access mutable top-level'
has "$OUT" 'cannot capture non-Send'
has "$OUT" '"applicability":"maybe"'
hasnt "$OUT" '"applicability":"machine"'
cmp main.pion "$TMP/want"
run 1 "$PIONC" check --fix --json
has "$OUT" '"fixed":0'
has "$OUT" 'cannot access mutable top-level'
has "$OUT" '"applicability":"maybe"'
cmp main.pion "$TMP/want"
echo "mutex: fixed only the lock, retained both spawn errors and maybe edits, repeat 0"

# 14. Neither a nested update nor the first pass over an inner unlock
# may publish another lock's mutable payload.
for body in \
  'b.update(fn(_) { v })' \
  'c.update(fn(_) { Box::{ xs: v } })' \
  'b.update(fn(w) { if true { v } else { w } })' \
  'let w = b.lock()\nignore(w)\nb.unlock(v)'; do
  printf 'struct Box { xs : Array[Int] }\npub fn f(m : Mutex[Array[Int]], b : Mutex[Array[Int]], c : Mutex[Box]) -> Unit {\nlet v = m.lock()\n%b\nm.unlock()\n}\n' "$body" > main.pion
  cp main.pion "$TMP/orig"
  run 1 "$PIONC" check --fix --json
  has "$OUT" '"fixed":0'
  has "$OUT" E_NOT_SEND
  hasnt "$OUT" '"applicability":"machine"'
  cmp main.pion "$TMP/orig"
done
echo "mutex: 4 cross-lock aliases rejected, exit 1, zero edits, unchanged bytes"

# 15. Dropping the annotation on v would erase an unrelated error.
# Restore that file, keep the sibling error and fix only the independent pair.
printf 'pub fn wrong(m : Mutex[Array[Int]]) -> Unit {\n  let v : String = m.lock()\n  ignore(v)\n  m.unlock()\n}\n' > main.pion
printf 'pub fn sibling() -> Unit { let x : Int = "unchanged"; ignore(x) }\n' > sibling.pion
printf 'pub fn good(m : Mutex[Array[String]]) -> Unit {\n  let v = m.lock()\n  v.clear()\n  m.unlock(["https://example.com", "a)//b"]) // keep\n}\n' > good.pion
cp main.pion "$TMP/orig"
cp sibling.pion "$TMP/sibling"
printf 'pub fn good(m : Mutex[Array[String]]) -> Unit {\n  m.update(fn(v) {\n  v.clear()\n  ["https://example.com", "a)//b"]\n  }) // keep\n}\n' > "$TMP/want"
run 1 "$PIONC" check --fix --json
has "$OUT" '"fixed":2'
has "$OUT" E_NOT_SEND
has "$OUT" E_TYPE_MISMATCH
has "$OUT" sibling.pion
has "$OUT" 'type mismatch in `let x`'
hasnt "$OUT" '"applicability":"machine"'
cmp main.pion "$TMP/orig"
cmp sibling.pion "$TMP/sibling"
cmp good.pion "$TMP/want"
echo "mutex: restored failed preview, kept sibling diagnostic and fixed quoted slashes"

# 16. Recursive `src/**/*.pion` and `tests/**/*_test.pion` grouping within one flat package namespace:
#     nested dirs (including same-basename files) are read together, nested
#     `pion.toml` sub-packages / hidden dirs / symlink loops are skipped,
#     `[targets]` rules match full relative paths, `unchecked_test_files` /
#     `check --include-tests` / `test` / `bench` / `query` agree on nested
#     `*_test.pion`, single-file errors name the enclosing package root, and
#     `lint --fix` works on nested files without emitting `unread_dirs` or
#     tripping on non-test `tests/fixtures/*.pion`.
mkdir -p "$TMP/deep/app/src/parts" "$TMP/deep/app/src/a" "$TMP/deep/app/src/b/deep" "$TMP/deep/app/src/own" "$TMP/deep/app/src/.hidden" "$TMP/deep/app/src/sub" "$TMP/deep/app/src/img" "$TMP/deep/app/tests/a/b" "$TMP/deep/app/tests/subpkg" "$TMP/deep/app/tests/.hidden" "$TMP/deep/app/tests/fixtures" "$TMP/deep/dep/src"
printf '[package]\nname = "app"\nversion = "0.1.0"\n\n[dependencies]\ndep = { path = "../dep" }\n\n[targets]\n"src/sub/wasm_only.pion" = ["wasm32"]\n"tests/a/b/wasm_only_test.pion" = ["wasm32"]\n' > "$TMP/deep/app/pion.toml"
printf '[package]\nname = "dep"\nversion = "0.1.0"\n' > "$TMP/deep/dep/pion.toml"
printf 'pub fn one() -> Int { 1 }\n' > "$TMP/deep/dep/src/dep.pion"
printf 'import "dep"\npub fn a() -> Int { dep::one() + x() + y() }\npub fn main(w : World) -> Int {\n  io_println(w, a().to_string())\n  0\n}\n' > "$TMP/deep/app/src/a.pion"
printf 'pub fn b() -> Int { "bad" }\n' > "$TMP/deep/app/src/parts/b.pion"
printf 'pub fn ua() -> Int { 10 }\n' > "$TMP/deep/app/src/a/util.pion"
printf 'pub fn ub() -> Int { 20 }\n' > "$TMP/deep/app/src/b/util.pion"
printf 'pub fn x() -> Int { ua() + y() }\n' > "$TMP/deep/app/src/a/x.pion"
printf 'pub fn y() -> Int { ub() }\n' > "$TMP/deep/app/src/b/deep/y.pion"
printf 'import "dep"\npub fn deep_need_dep() -> Int { dep::one() }\n' > "$TMP/deep/app/src/b/deep/dep_user.pion"
printf 'test "nested x" { assert(x() == 30, "x") }\n' > "$TMP/deep/app/src/a/x_test.pion"
printf 'test "nested tests x" { assert(x() == 30, "tx") }\n' > "$TMP/deep/app/tests/a/b/deep_test.pion"
printf 'test "wasm only test" { let z : Int = "wasm-test-err"; ignore(z) }\n' > "$TMP/deep/app/tests/a/b/wasm_only_test.pion"
printf '[package]\nname = "tsub"\nversion = "0.1.0"\n' > "$TMP/deep/app/tests/subpkg/pion.toml"
printf 'invalid syntax !!!\n' > "$TMP/deep/app/tests/subpkg/bad_test.pion"
printf 'invalid syntax !!!\n' > "$TMP/deep/app/tests/.hidden/bad_test.pion"
printf 'invalid syntax !!!\n' > "$TMP/deep/app/tests/fixtures/bad.pion"
ln -s .. "$TMP/deep/app/tests/loop"
printf 'pub fn wasm_only() -> Int { "wasm-err" }\n' > "$TMP/deep/app/src/sub/wasm_only.pion"
printf 'pub fn lint_me() -> Int {\n  let mut v = 1\n  v\n}\n' > "$TMP/deep/app/src/sub/lint_me.pion"
printf '[package]\nname = "own"\nversion = "0.1.0"\n' > "$TMP/deep/app/src/own/pion.toml"
printf 'invalid syntax !!!\n' > "$TMP/deep/app/src/own/bad.pion"
printf 'invalid syntax !!!\n' > "$TMP/deep/app/src/.hidden/bad.pion"
ln -s .. "$TMP/deep/app/src/loop"
: > "$TMP/deep/app/src/img/x.png"
cd "$TMP/deep"
run 1 "$PIONC" check app
has "$OUT" 'src/parts/b.pion'
has "$OUT" 'E_TYPE_MISMATCH'
hasnt "$OUT" 'unread_dirs'
hasnt "$ERR" 'are not read'
printf 'pub fn b() -> Int { 2 }\n' > "$TMP/deep/app/src/parts/b.pion"
run 0 "$PIONC" check --json app
[ "$OUT" = '{"ok":true,"diagnostics":[],"unchecked_test_files":2}' ] || fail "check clean nested: $OUT"
[ -z "$ERR" ] || fail "--json prints a note: $ERR"
run 1 "$PIONC" check --target wasm32 app
has "$OUT" 'src/sub/wasm_only.pion'
has "$OUT" 'E_TYPE_MISMATCH'
printf 'pub fn wasm_only() -> Int { 3 }\n' > "$TMP/deep/app/src/sub/wasm_only.pion"
run 1 "$PIONC" check --include-tests --target wasm32 app
has "$OUT" 'tests/a/b/wasm_only_test.pion'
has "$OUT" 'E_TYPE_MISMATCH'
run 1 "$PIONC" check app/src/b/deep/dep_user.pion
has "$OUT" '`pionc check app`: a file checked by itself has no dependencies'
# Nested `*_test.pion` consistency across check / check --include-tests / test / bench / query.
printf 'test "nested tests x" { let z : Int = "bad"; ignore(z) }\n' > "$TMP/deep/app/tests/a/b/deep_test.pion"
run 1 "$PIONC" check --include-tests app
has "$OUT" 'tests/a/b/deep_test.pion'
has "$OUT" 'E_TYPE_MISMATCH'
printf 'test "nested tests x" { assert(x() == 30, "tx") }\n' > "$TMP/deep/app/tests/a/b/deep_test.pion"
run 0 "$PIONC" check --include-tests app
[ "$OUT" = '{"ok":true,"diagnostics":[]}' ] || fail "check --include-tests nested: $OUT"
run 0 "$PIONC" test --json app
has "$OUT" '"passed":2'
run 0 "$PIONC" query analyze --include-tests --json app
has "$OUT" 'tests/a/b/deep_test.pion'
run 0 "$PIONC" bench app
has "$ERR" '2 *_test.pion file(s) skipped by pionc bench'
# Running a nested test file directly works.
mkdir -p "$TMP/solo/tests/a/b"
printf 'test "solo" { assert(1 + 1 == 2, "ok") }\n' > "$TMP/solo/tests/a/b/solo_test.pion"
run 0 "$PIONC" test --json "$TMP/solo/tests/a/b/solo_test.pion"
has "$OUT" '"passed":1'
# Same-basename files build, run (cold + warm CAS hit), query, doc, and pass lint --fix.
run 0 "$PIONC" query defs --json app
has "$OUT" 'src/a/util.pion'
has "$OUT" 'src/b/util.pion'
run 0 "$PIONC" doc --json app
has "$OUT" '"ua"'
has "$OUT" '"ub"'
run 0 "$PIONC" run app
[ "$OUT" = '51' ] || fail "run nested app cold: $OUT"
run 0 env PION_CAS_TRACE=1 "$PIONC" run app
[ "$OUT" = '51' ] || fail "run nested app warm: $OUT"
has "$ERR" 'HIT'
run 0 "$PIONC" lint --fix --json app
has "$OUT" '"ok":true'
has "$OUT" '"fixed":1'
has "$OUT" 'src/sub/lint_me.pion'
run 0 "$PIONC" lint --json app
[ "$OUT" = '{"ok":true,"diagnostics":[]}' ] || fail "lint after fix: $OUT"
# `src/` and `tests/` themselves follow a symlink to a directory, while nested symlink dirs under
# them remain skipped.
mkdir -p "$TMP/symsrc/real_src/sub" "$TMP/symsrc/real_tests/sub" "$TMP/symsrc/app"
printf '[package]\nname = "symsrc_app"\nversion = "0.1.0"\n' > "$TMP/symsrc/app/pion.toml"
printf 'pub fn top() -> Int { sub_val() }\n' > "$TMP/symsrc/real_src/lib.pion"
printf 'pub fn sub_val() -> Int { 7 }\n' > "$TMP/symsrc/real_src/sub/val.pion"
printf 'test "symsrc" { assert(top() == 7, "ok") }\n' > "$TMP/symsrc/real_src/sub/val_test.pion"
printf 'test "symtests" { assert(top() == 7, "ok") }\n' > "$TMP/symsrc/real_tests/sub/t_test.pion"
ln -s .. "$TMP/symsrc/real_src/sub/loop"
ln -s .. "$TMP/symsrc/real_tests/sub/loop"
ln -s "$TMP/symsrc/real_src" "$TMP/symsrc/app/src"
ln -s "$TMP/symsrc/real_tests" "$TMP/symsrc/app/tests"
cd "$TMP/symsrc"
run 0 "$PIONC" check --include-tests app
[ "$OUT" = '{"ok":true,"diagnostics":[]}' ] || fail "check symlink src/tests: $OUT"
run 0 "$PIONC" test --json app
has "$OUT" '"passed":2'
echo "recursive src/**/*.pion + tests/**/*_test.pion, stop boundaries, symlink src/tests/, same-basename files, targets, tests, fixit, and lint --fix verified"

echo "PASS: check_include_tests"
