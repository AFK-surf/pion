#!/bin/sh
# Constant-initialization order through callables stored in constants, across
# files: `(C.f)()`, `(C.inner.f)()`, a struct constant passed to a function that
# calls its field, struct spreads, tuple / array closure constants and closures
# that call another file's function that reads a third file's constant. The
# reading constant must be initialized after every constant the stored callable
# reads (a wrong order reads the zero value), in one file and split over several
# files, cold and incremental (edit the read constant, edit the closure body),
# with PION_SIG_VERIFY_DEMAND=1, native dev / --release and Wasm32. Also a
# field passed as an argument, a method calling a field of `self` and `for`
# over a constant array of functions, and what an initializer runs without naming
# it (`==`, `#into`, a constant in a pattern); a cycle through any of them is
# E_CONST_CYCLE.
set -eu

ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
PIONC="${1:-$ROOT_DIR/out/pionc2}"
case "$PIONC" in
  /*) ;;
  *) PIONC="$PWD/$PIONC" ;;
esac
TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/pion-cfdef-init.XXXXXX")
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_QBE="${PION_QBE:-$ROOT_DIR/out/qbe}"
export PION_RT_LIB="${PION_RT_LIB:-$ROOT_DIR/out/libpionrt.a}"
export PION_TEST_STAT_RACY_MS=0
unset PION_SIG_VERIFY_DEMAND PION_SIG_FORCE_FULL || true

HAVE_NODE=0
if command -v node > /dev/null 2>&1; then
  HAVE_NODE=1
fi

fail() {
  echo "FAIL: cfdef_closure_const_init $*" >&2
  exit 1
}

N=0
# build_run <cas> <verify 0|1> <what> <want> <args...>: build on CAS <cas>
# (under PION_SIG_VERIFY_DEMAND=1 when <verify> is 1) and check the output.
# The environment goes to "$PIONC" itself: an assignment prefix on a shell
# function call stays set after it returns in POSIX sh, and build_run must run
# in this shell to count N.
build_run() {
  cas="$1"
  verify="$2"
  what="$3"
  want="$4"
  shift 4
  N=$((N + 1))
  out="$TMP_DIR/bin$N"
  if [ "$verify" = 1 ]; then
    PION_CACHE_DIR="$cas" PION_SIG_VERIFY_DEMAND=1 "$PIONC" build -o "$out" "$@" > "$TMP_DIR/err" 2>&1 \
      || { cat "$TMP_DIR/err" >&2; fail "$what: build failed"; }
  else
    PION_CACHE_DIR="$cas" "$PIONC" build -o "$out" "$@" > "$TMP_DIR/err" 2>&1 \
      || { cat "$TMP_DIR/err" >&2; fail "$what: build failed"; }
  fi
  got=$("$out") || fail "$what: run failed"
  [ "$got" = "$want" ] || fail "$what: output '$got', want '$want'"
}

check_case() {
  name="$1"
  want="$2"
  dir="$TMP_DIR/$name"
  shift 2
  files=""
  for f in "$@"; do
    files="$files $dir/$f"
  done
  # shellcheck disable=SC2086
  build_run "$TMP_DIR/cas_$name" 0 "$name multi-file cold" "$want" $files
  # shellcheck disable=SC2086
  build_run "$TMP_DIR/cas_$name" 1 "$name multi-file warm verify" "$want" $files
  # shellcheck disable=SC2086
  build_run "$TMP_DIR/cas_${name}_rel" 0 "$name multi-file --release" "$want" --release $files
  # shellcheck disable=SC2086
  cat $files > "$dir/one.pion"
  build_run "$TMP_DIR/cas_${name}_one" 0 "$name single file" "$want" "$dir/one.pion"
  if [ "$HAVE_NODE" = 1 ]; then
    for mode in "" --release; do
      # shellcheck disable=SC2086
      PION_CACHE_DIR="$TMP_DIR/cas_${name}_w" "$PIONC" build $mode --target wasm32 -o "$dir/app.wasm" $files \
        > "$TMP_DIR/err" 2>&1 || { cat "$TMP_DIR/err" >&2; fail "$name wasm32 $mode: build failed"; }
      got=$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$dir/app.wasm") || fail "$name wasm32 $mode: run failed"
      [ "$got" = "$want" ] || fail "$name wasm32 $mode: output '$got', want '$want'"
    done
  fi
}

# edit_case <name> <file> <sed-expr> <want> <files...>: edit one file, rebuild
# incrementally on the case's CAS (also under PION_SIG_VERIFY_DEMAND=1) and
# cold.
edit_case() {
  name="$1"
  file="$2"
  expr="$3"
  want="$4"
  dir="$TMP_DIR/$name"
  shift 4
  sed "$expr" "$dir/$file" > "$dir/$file.new"
  cmp -s "$dir/$file" "$dir/$file.new" && fail "$name: edit '$expr' changed nothing"
  mv "$dir/$file.new" "$dir/$file"
  files=""
  for f in "$@"; do
    files="$files $dir/$f"
  done
  # shellcheck disable=SC2086
  build_run "$TMP_DIR/cas_$name" 0 "$name warm after $file edit" "$want" $files
  # shellcheck disable=SC2086
  build_run "$TMP_DIR/cas_$name" 1 "$name warm verify after $file edit" "$want" $files
  # shellcheck disable=SC2086
  build_run "$TMP_DIR/cas_${name}_cold$N" 0 "$name cold after $file edit" "$want" $files
}

mk() {
  mkdir -p "$TMP_DIR/$1"
  cat > "$TMP_DIR/$1/$2"
}

# 1. `(C.f)()`: the closure stored in a struct constant reads a constant of
#    another file (literal and computed initializers).
mk field a.pion <<'PION'
struct Cb { f : () -> Int }
let C : Cb = Cb::{ f: fn() -> Int { E + 5 } }
let D : Int = (C.f)()
PION
mk field b.pion <<'PION'
let E : Int = 41
let E2 : Int = twice(E)
fn twice(x : Int) -> Int { x * 2 }
let C2 : Cb = Cb::{ f: fn() -> Int { E2 + 1 } }
let D2 : Int = (C2.f)()
pub fn main(w : World) -> Unit { io_println(w, "D=" + D.to_string() + " D2=" + D2.to_string()) }
PION
check_case field "D=46 D2=83" a.pion b.pion
edit_case field b.pion 's/let E : Int = 41/let E : Int = 51/' "D=56 D2=103" a.pion b.pion
edit_case field a.pion 's/E + 5/E + 7/' "D=58 D2=103" a.pion b.pion

# 2. Nested field, a function reference field, a struct constant passed to a
#    function that calls its field, and a method-call field call.
mk nested a.pion <<'PION'
struct In { f : () -> Int }
struct Out { inner : In, tag : Int }
struct Cb { f : () -> Int }
let O : Out = Out::{ inner: In::{ f: fn() -> Int { E + 1 } }, tag: 0 }
let N1 : Int = (O.inner.f)()
let R : Cb = Cb::{ f: read_e }
let N2 : Int = (R.f)()
let K : Cb = Cb::{ f: fn() -> Int { E + 3 } }
let N3 : Int = run(K)
let N4 : Int = K.f()
PION
mk nested b.pion <<'PION'
fn read_e() -> Int { E + 2 }
fn run(c : Cb) -> Int { (c.f)() }
PION
mk nested c.pion <<'PION'
fn seed() -> Int { 40 }
let E : Int = seed()
pub fn main(w : World) -> Unit {
  io_println(w, N1.to_string() + " " + N2.to_string() + " " + N3.to_string() + " " + N4.to_string())
}
PION
check_case nested "41 42 43 43" a.pion b.pion c.pion
edit_case nested c.pion 's/{ 40 }/{ 50 }/' "51 52 53 53" a.pion b.pion c.pion

# 3. Struct spread of a constant, tuple / array closure constants, and a
#    closure that calls another file's function reading a third file's constant.
mk spread a.pion <<'PION'
struct Cb { f : () -> Int, g : () -> Int }
let BASE : Cb = Cb::{ f: fn() -> Int { E + 1 }, g: fn() -> Int { 0 } }
let C : Cb = Cb::{ ..BASE, g: fn() -> Int { 9 } }
let S1 : Int = (C.f)()
let T : (() -> Int, Int) = (fn() -> Int { E + 2 }, 1)
let S2 : Int = (T.0)()
let A : Array[() -> Int] = [fn() -> Int { via() }]
let S3 : Int = (A[0])()
let P : Cb = Cb::{ f: fn() -> Int { via() }, g: fn() -> Int { 0 } }
let S4 : Int = (P.f)()
PION
mk spread b.pion <<'PION'
fn via() -> Int { E + 3 }
PION
mk spread c.pion <<'PION'
let E : Int = "abcd".length() * 10
pub fn main(w : World) -> Unit {
  io_println(w, S1.to_string() + " " + S2.to_string() + " " + S3.to_string() + " " + S4.to_string())
}
PION
check_case spread "41 42 43 43" a.pion b.pion c.pion
edit_case spread b.pion 's/E + 3/E + 4/' "41 42 44 44" a.pion b.pion c.pion

# 4. A field passed as a function argument, a method that calls a field of
#    `self` (constant, nested and call-result receivers, also bound to a local
#    first), `for` over a constant array of functions (also with an index that
#    shadows the array) and `#thread_local` bindings holding functions.
mk recv a.pion <<'PION'
let A1 : Int = apply(BOX.f)
let A2 : Int = BOX.go()
let A3 : Int = W.b.go()
let A4 : Int = mk_box().go()
let A5 : Int = { let mut s = 0; for g in FS { s = s + g(1) }; s }
let A6 : Int = apply(CB.f)
let A7 : Int = { let b = BOX; b.go() } + { let b = W.b; b.go() } + { let b = mk_box(); b.go() }
let A8 : Int = { let mut s = 0; for FS, g in FS { s = s + g(1) + FS }; s }
let A9 : Int = apply(TL_BOX.f) + TL_BOX.go() + { let mut s = 0; for g in TL_FS { s = s + g(1) }; s }
PION
mk recv b.pion <<'PION'
struct Box { f : (Int) -> Int }
struct Wr { b : Box }
let BOX : Box = Box::{ f: plus }
let CB : Box = Box::{ f: fn(x : Int) -> Int { x + Z + 1 } }
let W : Wr = Wr::{ b: BOX }
let FS : Array[(Int) -> Int] = [plus]
#thread_local let TL_BOX : Box = Box::{ f: fn(x : Int) -> Int { x + Z } }
#thread_local let TL_FS : Array[(Int) -> Int] = [plus]
fn apply(f : (Int) -> Int) -> Int { f(1) }
fn Box::go(self : Box) -> Int { let f = self.f; f(1) }
fn mk_box() -> Box { Box::{ f: fn(x : Int) -> Int { x + Z } } }
fn plus(x : Int) -> Int { x + Z }
PION
mk recv c.pion <<'PION'
let Z : Int = make()
fn make() -> Int { 41 }
pub fn main(w : World) -> Unit {
  io_println(w, A1.to_string() + " " + A2.to_string() + " " + A3.to_string() + " " + A4.to_string() + " " + A5.to_string() + " " + A6.to_string() + " " + A7.to_string() + " " + A8.to_string() + " " + A9.to_string())
}
PION
check_case recv "42 42 42 42 42 43 126 42 126" a.pion b.pion c.pion
edit_case recv c.pion 's/{ 41 }/{ 51 }/' "52 52 52 52 52 53 156 52 156" a.pion b.pion c.pion

# 5. What an initializer runs without naming it: the `equal` of a comparison, of
# `contains` and of a constant in a pattern, and the `#into` function of an
# argument and of `?`, also through a function, a closure and a type parameter.
mk unnamed a.pion <<'PION'
let U1 : Bool = mk(1) == mk(2)
let U2 : Bool = [mk(1)].contains(mk(2))
let U3 : Bool = both(Some(mk(1)), Some(mk(2)))
let U4 : Bool = is_red(Blue)
let U5 : Int = match (Blue, 1) { (RED, 1) => 1; _ => 0 }
let U6 : Int = takes(Src::{ v: 1 })
let U7 : Int = late(Src::{ v: 1 })()
let U8 : Int = match fails() { Ok(n) => n; Err(e) => e.v }
PION
mk unnamed b.pion <<'PION'
struct P { n : Int }
impl Eq for P { fn equal(self : P, o : P) -> Bool { self.n != o.n && Z > 40 } }
enum Col { Red; Blue }
impl Eq for Col { fn equal(a : Col, b : Col) -> Bool { ignore((a, b)); Z > 40 } }
let RED : Col = Red
struct Src { v : Int }
struct Dst { v : Int }
#into
fn Dst::from(s : Src) -> Dst { Dst::{ v: s.v + Z } }
fn mk(n : Int) -> P { P::{ n: n } }
fn both[T : Eq](a : T, b : T) -> Bool { a == b }
fn is_red(c : Col) -> Bool { c is RED }
fn takes(into d : Dst) -> Int { d.v }
fn late(s : Src) -> () -> Int { fn() -> Int { takes(s) } }
fn fails() -> Result[Int, Dst] {
  let r : Result[Int, Src] = Err(Src::{ v: 1 })
  Ok(r? + 1)
}
PION
mk unnamed c.pion <<'PION'
let Z : Int = make()
fn make() -> Int { 41 }
pub fn main(w : World) -> Unit {
  io_println(w, "\{U1} \{U2} \{U3} \{U4} \{U5} \{U6} \{U7} \{U8}")
}
PION
check_case unnamed "true true true true 1 42 42 42" a.pion b.pion c.pion
edit_case unnamed c.pion 's/{ 41 }/{ 51 }/' "true true true true 1 52 52 52" a.pion b.pion c.pion

# The same where neither the `equal` nor the `#into` function reads a constant itself: they
# call functions that they get. `T1` holds the comparison of a `#thread_local` binding.
mk unnamed_fn a.pion <<'PION'
#thread_local let TL : Bool = Get::{ f: read_z } == Get::{ f: fn() { 1 } }
let T1 : Bool = TL
let T2 : Bool = Get::{ f: read_z } == Get::{ f: fn() { 1 } }
let T3 : Int = takes(read_z)
let T4 : Int = match fails() { Ok(n) => n; Err(e) => e.v }
PION
mk unnamed_fn b.pion <<'PION'
struct Get { f : () -> Int }
impl Eq for Get { fn equal(self : Get, o : Get) -> Bool { (self.f)() > 40 && (o.f)() == 1 } }
struct Dst { v : Int }
#into
fn Dst::run(f : () -> Int) -> Dst { Dst::{ v: f() + 1 } }
fn takes(into d : Dst) -> Int { d.v }
fn fails() -> Result[Int, Dst] {
  Err(read_z)?
  Ok(1)
}
PION
mk unnamed_fn c.pion <<'PION'
let Z : Int = make()
fn make() -> Int { 41 }
fn read_z() -> Int { Z }
pub fn main(w : World) -> Unit { io_println(w, "\{T1} \{T2} \{T3} \{T4}") }
PION
check_case unnamed_fn "true true 42 42" a.pion b.pion c.pion
edit_case unnamed_fn c.pion 's/{ 41 }/{ 51 }/' "true true 52 52" a.pion b.pion c.pion
edit_case unnamed_fn b.pion 's/f() + 1/f() + 2/' "true true 53 53" a.pion b.pion c.pion

# 6. A cycle through a stored closure is E_CONST_CYCLE, in one file and split.
cycle_case() {
  cname="$1"
  for files in "a.pion b.pion" "one.pion"; do
    cat "$TMP_DIR/$cname/a.pion" "$TMP_DIR/$cname/b.pion" > "$TMP_DIR/$cname/one.pion"
    set --
    for f in $files; do
      set -- "$@" "$TMP_DIR/$cname/$f"
    done
    if PION_CACHE_DIR="$TMP_DIR/cas_$cname" "$PIONC" build -o "$TMP_DIR/$cname/bin" "$@" > "$TMP_DIR/err" 2>&1; then
      fail "$cname ($files): build succeeded, want E_CONST_CYCLE"
    fi
    grep -q E_CONST_CYCLE "$TMP_DIR/err" || { cat "$TMP_DIR/err" >&2; fail "$cname ($files): want E_CONST_CYCLE"; }
  done
}
mk cycle a.pion <<'PION'
struct Cb { f : () -> Int }
let C : Cb = Cb::{ f: fn() -> Int { A + 1 } }
PION
mk cycle b.pion <<'PION'
let A : Int = (C.f)()
pub fn main(w : World) -> Unit { io_println(w, A.to_string()) }
PION
cycle_case cycle
mk cycle_arg a.pion <<'PION'
struct Box { f : (Int) -> Int }
let BOX : Box = Box::{ f: pl }
fn pl(x : Int) -> Int { x + A }
PION
mk cycle_arg b.pion <<'PION'
let A : Int = apply(BOX.f)
fn apply(f : (Int) -> Int) -> Int { f(1) }
pub fn main(w : World) -> Unit { io_println(w, A.to_string()) }
PION
cycle_case cycle_arg
mk cycle_recv a.pion <<'PION'
struct Box { f : (Int) -> Int }
let BOX : Box = Box::{ f: fn(x : Int) -> Int { x + A } }
fn Box::go(self : Box) -> Int { let f = self.f; f(1) }
PION
mk cycle_recv b.pion <<'PION'
let A : Int = BOX.go()
pub fn main(w : World) -> Unit { io_println(w, A.to_string()) }
PION
cycle_case cycle_recv
mk cycle_unnamed a.pion <<'PION'
enum Col { Red; Blue }
impl Eq for Col { fn equal(a : Col, b : Col) -> Bool { ignore((a, b)); A } }
let RED : Col = Red
PION
mk cycle_unnamed b.pion <<'PION'
let A : Bool = is_red(Blue)
fn is_red(c : Col) -> Bool { c is RED }
pub fn main(w : World) -> Unit { io_println(w, A.to_string()) }
PION
cycle_case cycle_unnamed

echo "cfdef_closure_const_init: OK"
