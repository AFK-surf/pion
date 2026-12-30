#!/bin/sh
# The element type of a container that is created without one (`[]`, `[None]`,
# `Map([])`, `Channel::new(4)`) reaches it through every way of using it at once:
# a method, field, index, `match`, generic call, block, `if`, closure, ... (SPEC.md §3.2).
#   1. Each shape in cases / parts / late / handles.pion.in is built for each
#      element type, grown and read back, on one thread and across two: native dev and
#      `--release`, Wasm32, and ASan + LSan. So is `x as T` that names the type `x` has.
#   2. Where nothing decides the type, or two uses disagree, the program is rejected, never built.
#   3. A container whose elements nothing reads still builds.
#   4. So does what only passes on the half of an `Option` / `Result` that nothing shows, or
#      uses it (or an element) at a known type.
set -eu
. "$(dirname -- "$0")/../lib.sh"

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  *) PIONC="$(pwd)/$PIONC" ;;
esac
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
DIR="$ROOT_DIR/tests/e2e/container_elem_types"
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"
mkdir -p "$PION_CACHE_DIR" "$TMP_DIR/shapes" "$TMP_DIR/handles"

fail() {
  echo "FAIL: container_elem_types $*" >&2
  exit 1
}

# 1. `ELEM` is the element type, `_EL` the suffix of the functions made for it.
cp "$DIR/main.pion" "$DIR/tally.pion" "$DIR/elems.pion" "$DIR/generic.pion" "$DIR/values.pion" "$TMP_DIR/shapes/"
cp "$DIR/tally.pion" "$DIR/elems.pion" "$DIR/generic.pion" "$TMP_DIR/handles/"
cp "$DIR/main_handles.pion" "$TMP_DIR/handles/main.pion"
while read -r tag ty; do
  for f in kit cases parts late; do
    sed "s/_EL/_$tag/g; s/ELEM/$ty/g" "$DIR/$f.pion.in" > "$TMP_DIR/shapes/${f}_$tag.pion"
  done
  for f in kit handles; do
    sed "s/_EL/_$tag/g; s/ELEM/$ty/g" "$DIR/$f.pion.in" > "$TMP_DIR/handles/${f}_$tag.pion"
  done
done <<'EOF'
str String
rgb Rgb
tag Tag
byte Byte
dbl Double
int Int
nest ImmArray[Int]
EOF

check() {
  case "$(tail -n 1 "$2")" in
    *" checked, 0 wrong") echo "container_elem_types $1: $(tail -n 1 "$2")" ;;
    *) tail -n 20 "$2" >&2; fail "$1" ;;
  esac
}

CC_BIN="${CC:-cc}"
ASAN_LIB="${PION_RT_ASAN_LIB:-${PION_ASAN_RT_LIB:-$TMP_DIR/libpionrt_asan.a}}"
ASAN=1
if [ ! -s "$ASAN_LIB" ] && ! CC="$CC_BIN" sh "$ROOT_DIR/scripts/san-rt.sh" address "$ASAN_LIB"; then
  [ "${PION_REQUIRE_SANITIZERS:-0}" != 1 ] || fail "PION_REQUIRE_SANITIZERS=1 but cc -fsanitize=address is unavailable"
  echo "NOTE: cc -fsanitize=address unavailable; skipping container_elem_types ASan"
  ASAN=0
fi
LEAKS=1
[ "$(uname -s)" != Darwin ] || LEAKS=0  # no LeakSanitizer there
for P in shapes handles; do
  for MODE in "" --release; do
    "$PIONC" build $MODE -o "$TMP_DIR/app" "$TMP_DIR/$P"
    "$TMP_DIR/app" > "$TMP_DIR/out" 2>&1 || :
    check "$P native ${MODE:-dev}" "$TMP_DIR/out"
  done
  if command -v node >/dev/null 2>&1; then
    "$PIONC" build --release --target wasm32 -o "$TMP_DIR/app.wasm" "$TMP_DIR/$P"
    node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/app.wasm" > "$TMP_DIR/out" 2>&1 || :
    check "$P wasm32" "$TMP_DIR/out"
  fi
  if [ "$ASAN" = 1 ]; then
    "$PIONC" build --emit-obj "$TMP_DIR/app.o" "$TMP_DIR/$P"
    "$CC_BIN" -fsanitize=address "$TMP_DIR/app.o" "$ASAN_LIB" -lm -lpthread -o "$TMP_DIR/app_asan"
    ASAN_OPTIONS=detect_leaks=$LEAKS "$TMP_DIR/app_asan" > "$TMP_DIR/out" 2>&1 || :
    check "$P ASan" "$TMP_DIR/out"
  fi
done

# 2. One rejected use per function; its name starts with the code it must get, once.
wf > "$TMP_DIR/reject.pion" <<'EOF'
struct Bx[X] { mut v : X }
fn ints(a : Array[Int]) -> Int { a.length() }
fn strs(a : Array[String]) -> Int { a.length() }
fn oi(o : Option[Int]) -> Int { 0 }
fn os(o : Option[String]) -> Int { 0 }
fn put(c : Channel[String]) -> Unit { c.close() }
fn missing_let() -> Array[Int] { let x = []
  (Bx::{ v: x }).v }
fn missing_method() -> ImmArray[Int] { let x = []
  let y = x.to_imm()
  y }
fn missing_none() -> Int { let x = [None]
  x.length() }
fn missing_map() -> Map[String, Option[Int]] { let m = Map([("k", None)])
  m.copy() }
fn missing_payload() -> Bool { let o = Some([])
  o.is_some() }
fn missing_alias() -> Int { let x = []
  let y = x
  y.push("a")
  strs(x) }
fn missing_operand() -> Int { let x = [].copy()
  let y = x[0] + x[1]
  1 }
fn missing_field() -> Int { for x in [[]] { let y = x[0].s }
  1 }
fn mismatch_twice() -> Int { let x = []
  ints(x) + strs(x) }
fn mismatch_for() -> Int { for x in [[]] { x.push(1)
    let n = strs(x) }
  1 }
fn mismatch_match() -> Int { match Some([]) { Some(x) => { let f = fn() { x.push(1) }
    f()
    strs(x) }
  None => 0 } }
fn mismatch_store() -> Unit { let x = [None].copy()
  x[0] = "s" }
fn mismatch_part() -> Unit { let x = [(1, None)]
  x[0] = ("s", Some(1)) }
fn mismatch_key() -> Unit { let m = Map([(1, None)]).copy()
  m["a"] = Some(2) }
fn missing_send() -> Bool { let c = Channel::new(1)
  c.send("s") }
fn missing_recv() -> Int { let p = (1, Channel::new(1))
  p.1.recv().unwrap_or("s").length() }
fn missing_drain() -> Int { let c = Channel::new(1)
  let x = []
  let _ = c.try_drain(x, 1)
  strs(x) }
fn mismatch_chan() -> Unit { let c = Channel::new(1)
  let _ = c.recv()
  put(c) }
fn missing_ret() -> Int { let f = fn(c : Bool) { let x = []
    if c { return x }
    ["a"] }
  f(true).length() }
fn missing_mutex() -> Unit { let m = Mutex::new([])
  let f = fn() { m }
  f().set(["a"]) }
fn mismatch_mutex() -> Unit { let m = Mutex::new(None)
  m.set(Some(1))
  m.set(Some("s")) }
fn mismatch_callbacks() -> Int { let m = Mutex::new(None)
  m.with_lock(oi) + m.with_lock(os) }
fn mismatch_update() -> Unit { Mutex::new(None).update(fn(o : Option[Int]) { Some("s") }) }
fn mapkey_set() -> Unit { let m = Map([]).copy()
  m.set([1], 1) }
fn mapkey_contains() -> Bool { Map([]).contains([1]) }
fn main(world : World) -> Int { 0 }
EOF
"$PIONC" check --json "$TMP_DIR/reject.pion" > "$TMP_DIR/reject.json" && fail "accepted reject.pion"
python3 - "$TMP_DIR/reject.pion" "$TMP_DIR/reject.json" <<'PY'
import json, re, sys
lines = open(sys.argv[1]).read().split("\n")
fns, cur = [], ""
for l in lines:
    m = re.match(r"fn (\w+)", l)
    cur = m.group(1) if m else cur
    fns.append(cur)
diags = json.load(open(sys.argv[2]))["diagnostics"]
def lines_of(d):
    # Uses that want the same declaration to be of another type are one report, which lists the others.
    also = re.search(r"\(also at ([\d:, ]+)\)", d["fixit"])
    return [d["line"]] + [int(p.split(":")[0]) for p in (also.group(1).split(", ") if also else [])]
got = sorted((fns[l - 1], d["code"]) for d in diags for l in lines_of(d))
codes = {"missing": "E_MISSING_TYPE", "mismatch": "E_TYPE_MISMATCH", "mapkey": "E_MAP_KEY_TYPE"}
want = sorted((f, codes[f.split("_")[0]]) for f in set(fns) if f.split("_")[0] in codes)
assert got == want, "want %s, got %s" % (want, got)
print("container_elem_types: %d undecided or conflicting uses rejected" % len(want))
PY

# 3. Nothing reads the elements.
wf > "$TMP_DIR/unread.pion" <<'EOF'
fn count(t : Bool) -> Int {
  let mut n = [].length() + [None as Option[Int]].length() + Map([]).length() + [[]].copy().length()
  n = n + (if t { [] } else { [None as Option[Int]] }).to_imm().length() + Map([]).keys().length()
  for x in [] {
    let _ = x
    n = n + 100
  }
  if [].is_empty() && ([].pop() as Option[Int]).is_none() && [] == [] && [None as Option[Int]] != [] && ![].contains("a") {
    n = n + 10
  }
  let _ = []
  let _ = Map([])
  let _ = Channel::new(1)
  let _ = Mutex::new([])
  [].clear()
  n
}

fn main(world : World) -> Int {
  io_println(world, count(true).to_string() + " " + count(false).to_string())
  0
}
EOF
for MODE in "" --release; do
  [ "$("$PIONC" run $MODE "$TMP_DIR/unread.pion")" = "12 13" ] || fail "unread containers ${MODE:-dev}"
done

# 4. Open `Result` in `match Ok(1)` is rejected when nothing fixes `Err`, while
# containers with inferred element types still build under a concrete `Result`.
{
  wf <<'EOF'
struct P { mut n : Int }
struct Bx[X] { v : X }
trait Name { fn name(self : Self) -> String }
impl Name for Int { fn name(self : Int) -> String { self.to_string() } }
fn log(s : String) -> Unit { ignore(s) }
fn gid[T](x : T) -> T { x }
fn geq[T : Eq](x : T, y : T) -> Bool { x == y }
EOF
  awk '{ printf "fn use_%d(w : World) -> Int {\n  match Ok(1) {\n    Ok(q) => q\n    Err(e) => {\n      %s\n      0\n    }\n  }\n}\n", NR, $0 }' <<'EOF'
let x = e; ignore(x)
log(e)
io_println(w, e)
let s : String = e; let d : Double = e; log(s + d.to_string())
return e
panic(e)
if e { log("a") }
let z = e && e || !e; ignore(z)
match e { "a" => (); _ => () }
log(e + "a")
log("a" + e)
let z = e + 1.5; log(z.to_string())
let z = 2L * e; log(z.to_string())
ignore(e == "a" || e < 2L)
ignore([e, e].length())
let o : Option[Int] = Some(e); ignore(o.is_some())
ignore(geq(gid(e), "a"))
ignore(Bx::{ v: e })
ignore(P::{ ..e }.n)
let d : dyn Name = e; log(d.name())
for x in [e] { log(x) }
let f = fn() { log(e) }; f()
let f = fn() -> String { e }; log(f())
match (e, 1) { t => { let f = fn() { ignore(t) }; f() } }
scope(w, fn(s) { spawn(s, fn() { ignore(e) }) })
match (None as Option[String]) { Some(x) => { let f = fn() { log(x) }; f() }; None => () }
EOF
} > "$TMP_DIR/half_open.pion"
"$PIONC" check --json "$TMP_DIR/half_open.pion" > "$TMP_DIR/half_open.json" && fail "accepted half_open.pion"
python3 - "$TMP_DIR/half_open.json" <<'PY'
import json, sys
ds = json.load(open(sys.argv[1]))["diagnostics"]
assert ds and all(d["code"] == "E_MISSING_TYPE" for d in ds), ds
print("container_elem_types: %d open Result match uses rejected" % len(ds))
PY
{
  wf <<'EOF'
struct P { mut n : Int }
fn log(s : String) -> Unit { ignore(s) }
EOF
  awk '{ printf "fn use_%d(w : World) -> Int {\n  match (Ok(1) as Result[Int, String]) {\n    Ok(q) => q\n    Err(e) => {\n      ignore(e)\n      %s\n      0\n    }\n  }\n}\n", NR, $0
         sum = sum " + use_" NR "(world)" }
    END { print "fn main(world : World) -> Int {\n  io_println(world, (0" sum " - " NR ").to_string())\n  0\n}" }' <<'EOF'
io_println(w, [][0])
ignore(env_get(w, [][0]))
io_println(w, [][0] + "a")
let z = [][0] * 1.5; log(z.to_string())
ignore(P::{ ..[][0] }.n)
for x in [] { io_println(w, x + "a") }
for x in [] { let f = fn() { log(x) }; f() }
for x in [] { let mut y = x; y += 1.5; log(y.to_string()) }
for x in [] { let z = x || x; ignore(z) }
for x in [] { if x is true { return 1 } }
let o : Option[Bool] = Some([][0]); match o { Some(false) => (); _ => () }
for xs in [[]] { for x in xs { io_println(w, x) } }
match Some([]) { Some(xs) => io_println(w, xs[0]); None => () }
EOF
} > "$TMP_DIR/half.pion"
for MODE in "" --release; do
  [ "$("$PIONC" run $MODE "$TMP_DIR/half.pion")" = 0 ] || fail "uses of an open half ${MODE:-dev}"
done
if command -v node >/dev/null 2>&1; then
  "$PIONC" build --release --target wasm32 -o "$TMP_DIR/app.wasm" "$TMP_DIR/half.pion"
  [ "$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/app.wasm")" = 0 ] || fail "uses of an open half wasm32"
fi

echo "[PASS] container_elem_types"
