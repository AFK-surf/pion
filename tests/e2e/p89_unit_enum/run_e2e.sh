#!/bin/sh
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

CAS_DIR="$TMP_DIR/cas"
mkdir -p "$CAS_DIR"
export PION_CACHE_DIR="$CAS_DIR"

# =====================================================================
# Part 1: Core + Option niche + Struct/Enum/Tuple + FlatTok Array/FixedArray +
#         Map/vmap composite key & generic GKey[Int]/GKey[Color] (both orders) +
#         Forward-ref Map[FwdColor, Int] + Result[Color, Int]/Result[Int, Color] +
#         GenUnit[T] boxed control + #derive(Eq) + dyn Trait + jtbl
#         (Runs on Native dev, Native release, ASan/LSan, and Wasm32!)
# =====================================================================
cat > "$TMP_DIR/p89_core.pion" <<'EOF'
// Forward reference: Map[FwdColor, Int] used BEFORE `enum FwdColor` is declared!
struct FwdMapHolder {
  m : Map[FwdColor, Int]
}

fn read_fwd_map(h : FwdMapHolder, k : FwdColor) -> Int {
  h.m.get(k).unwrap_or(-1)
}

enum FwdColor {
  Cyan
  Magenta
  Yellow
}

enum A {
  A1
  A2
}

enum A__Int {
  B1
  B2
}

#derive(Eq)
enum Color {
  Red
  Green
  Blue
}

enum Day {
  Mon
  Tue
  Wed
  Thu
  Fri
  Sat
  Sun
}

// Generic payload-less enum: MUST stay boxed (control case)
enum GenUnit[T] {
  U1
  U2
}

#derive(Eq)
struct Palette {
  primary : Color
  name : String
}

struct OptHolder {
  c : Color
  oc : Option[Color]
  n : Int
}

val struct FlatTok {
  kind : Color
  opt : Option[Color]
  n : Int
}

struct GKey[T] {
  a : T
  b : Int
}

enum Payload {
  One(Color)
  Maybe(Option[Color])
  Text(String)
}

trait Label {
  fn label(self : Self) -> String
}

impl Label for Color {
  fn label(self : Color) -> String {
    match self {
      Color::Red => "red"
      Color::Green => "green"
      Color::Blue => "blue"
    }
  }
}

let DEF_COLOR : Color = Color::Green
let DEF_OPT : Option[Color] = Some(Color::Blue)

fn id_gen[T](x : T) -> T {
  x
}

fn wrap_opt_gen[T](x : T) -> Option[T] {
  Some(x)
}

fn color_code(c : Color) -> Int {
  match c {
    Color::Red => 10
    Color::Green => 20
    Color::Blue => 30
  }
}

fn day_num(d : Day) -> Int {
  match d {
    Day::Mon => 1
    Day::Tue => 2
    Day::Wed => 3
    Day::Thu => 4
    Day::Fri => 5
    Day::Sat => 6
    Day::Sun => 7
  }
}

fn day_dynamic(d : Day, first : Int) -> Int {
  match d {
    Day::Mon => first
    Day::Tue => 2
    Day::Wed => 3
    Day::Thu => 4
    Day::Fri => 5
    Day::Sat => 6
    Day::Sun => 7
  }
}

fn try_color_sum(a : Option[Color], b : Option[Color]) -> Option[Int] {
  let ca = a?
  let cb = b?
  Some(color_code(ca) + color_code(cb))
}

fn make_opt_color(flag : Bool) -> Option[Color] {
  if flag {
    Some(.Blue)
  } else {
    None
  }
}

fn test_basic_and_jtbl() -> Int {
  let r = Color::Red
  let g = DEF_COLOR
  let b : Color = .Blue
  let mut acc = color_code(r) + color_code(g) + color_code(b)
  if r == Color::Red && r != g && g == Color::Green {
    acc += 1
  }
  if b is Color::Blue {
    acc += 2
  }
  if !(r is Color::Green) {
    acc += 4
  }
  let g2 = id_gen(g)
  if g2 == Color::Green {
    acc += 8
  }
  let days : Array[Day] = [Day::Mon, Day::Tue, Day::Wed, Day::Thu, Day::Fri, Day::Sat, Day::Sun]
  let mut dsum = 0
  for d in days {
    let n = day_num(d)
    if day_dynamic(d, n) != n { return -1 }
    dsum += n
  }
  // 60 + 15 + 28 = 103
  acc + dsum
}

fn test_option_niche() -> Int {
  let o1 = make_opt_color(true)
  let o2 = make_opt_color(false)
  let o3 = wrap_opt_gen(Color::Red)
  let o4 = DEF_OPT
  let mut acc = 0
  if o1.is_some() && o2.is_none() {
    acc += 1
  }
  acc += color_code(o1.unwrap_or(Color::Red))
  acc += color_code(o2.unwrap_or(Color::Green))
  if o3 is Some(Color::Red) {
    acc += 5
  }
  if o4 is Some(c) {
    acc += color_code(c)
  }
  let s1 = try_color_sum(o1, o3).unwrap_or(-1)
  let s2 = try_color_sum(o1, o2).unwrap_or(99)
  // 1 + 30 + 20 + 5 + 30 + 40 + 99 = 225
  acc + s1 + s2
}

fn test_containers_and_eq() -> Int {
  let p1 = Palette::{ primary: Color::Red, name: "warm" }
  let p2 = Palette::{ primary: Color::Red, name: "warm" }
  let p3 = Palette::{ primary: Color::Green, name: "warm" }
  let h1 = OptHolder::{ c: Color::Blue, oc: Some(Color::Red), n: 0 }
  let mut acc = 0
  if p1 == p2 && p1 != p3 && h1.c == Color::Blue && (h1.oc is Some(Color::Red)) {
    acc += 10
  }
  let e1 = Payload::One(Color::Blue)
  let e2 = Payload::Maybe(Some(Color::Green))
  let e3 = Payload::Text("hi")
  acc += match e1 {
    Payload::One(c) => color_code(c)
    Payload::Maybe(oc) => color_code(oc.unwrap_or(Color::Red))
    Payload::Text(s) => s.length()
  }
  acc += match e2 {
    Payload::One(c) => color_code(c)
    Payload::Maybe(oc) => color_code(oc.unwrap_or(Color::Red))
    Payload::Text(s) => s.length()
  }
  acc += match e3 {
    Payload::One(c) => color_code(c)
    Payload::Maybe(oc) => color_code(oc.unwrap_or(Color::Red))
    Payload::Text(s) => s.length()
  }
  let tup : (Color, Option[Color], String) = (Color::Red, Some(Color::Blue), "ok")
  acc += color_code(tup.0) + color_code(tup.1.unwrap_or(Color::Green)) + tup.2.length()

  let arr : Array[Color] = [Color::Red, Color::Green]
  arr.push(Color::Blue)
  if arr.contains(Color::Green) && !arr.contains(Color::Red) == false {
    acc += 1
  }
  let popped = arr.pop().unwrap_or(Color::Red)
  acc += color_code(popped)

  let farr : FixedArray[Color] = FixedArray::make(3, Color::Green)
  farr[0] = Color::Red
  farr[2] = Color::Blue
  acc += color_code(farr[0]) + color_code(farr[1]) + color_code(farr[2])

  let oarr : Array[Option[Color]] = [None, Some(Color::Red), Some(Color::Blue)]
  oarr.push(Some(Color::Green))
  let mut osum = 0
  for oc in oarr {
    osum += match oc {
      Some(c) => color_code(c)
      None => 1
    }
  }
  // 10 + 30 + 20 + 2 + 10 + 30 + 2 + 1 + 30 + 60 + (1 + 10 + 30 + 20) = 256
  acc + osum
}

fn test_flat_tok_arrays() -> Int {
  let toks : Array[FlatTok] = [
    FlatTok::{ kind: Color::Red, opt: None, n: 1 },
    FlatTok::{ kind: Color::Green, opt: Some(Color::Blue), n: 2 },
  ]
  toks.push(FlatTok::{ kind: Color::Blue, opt: Some(Color::Red), n: 3 })
  toks[0] = FlatTok::{ kind: Color::Green, opt: Some(Color::Green), n: 4 }
  let cp = toks.copy()
  let mut acc = 0
  for t in cp {
    acc += color_code(t.kind) + color_code(t.opt.unwrap_or(Color::Red)) + t.n
  }
  let ftoks : FixedArray[FlatTok] = FixedArray::make(2, FlatTok::{ kind: Color::Red, opt: None, n: 5 })
  ftoks[1] = FlatTok::{ kind: Color::Blue, opt: Some(Color::Green), n: 6 }
  acc += color_code(ftoks[0].kind) + ftoks[0].n + color_code(ftoks[1].opt.unwrap_or(Color::Red)) + ftoks[1].n
  // cp: (20+20+4) + (20+30+2) + (30+10+3) = 44 + 52 + 43 = 139
  // ftoks: (10+5) + (20+6) = 41 -> total 180
  acc
}

fn test_maps_and_gkey() -> Int {
  let m1 : Map[Color, Int] = Map::new()
  m1.set(Color::Red, 100)
  m1.set(Color::Green, 200)
  m1.set(Color::Blue, 300)
  m1.set(Color::Green, 250)
  let mut acc = m1.get(Color::Red).unwrap_or(0) + m1.get(Color::Green).unwrap_or(0)
  if m1.contains(Color::Blue) {
    acc += 1
  }
  m1.remove(Color::Blue)
  if !m1.contains(Color::Blue) {
    acc += 2
  }
  let ks = m1.keys()
  let mut ksum = 0
  for k in ks {
    ksum += color_code(k)
  }
  acc += ksum

  let m2 : Map[String, Color] = Map::new()
  m2.set("a", Color::Red)
  m2.set("b", Color::Blue)
  acc += color_code(m2.get("a").unwrap_or(Color::Green)) + color_code(m2.get("b").unwrap_or(Color::Green))

  let m3 : Map[(Color, Int), Array[Int]] = Map::new()
  m3.set((Color::Red, 1), [1, 2, 3])
  m3.set((Color::Blue, 2), [10, 20])
  let v1 = m3.get((Color::Red, 1)).unwrap_or([])
  let v2 = m3.get((Color::Blue, 2)).unwrap_or([])
  acc += v1.length() + v2[1]

  // Generic GKey[Int] and GKey[Color] in BOTH orders (distinct vmap layouts!)
  let mi : Map[GKey[Int], String] = Map::new()
  mi.set(GKey::{ a: 7, b: 1 }, "abcd")
  let mc : Map[GKey[Color], String] = Map::new()
  mc.set(GKey::{ a: Color::Blue, b: 2 }, "xyz")
  acc += mi.get(GKey::{ a: 7, b: 1 }).unwrap_or("").length()
  acc += mc.get(GKey::{ a: Color::Blue, b: 2 }).unwrap_or("").length()

  let mc2 : Map[GKey[Color], Int] = Map::new()
  mc2.set(GKey::{ a: Color::Red, b: 9 }, 11)
  let mi2 : Map[GKey[Int], Int] = Map::new()
  mi2.set(GKey::{ a: 9, b: 9 }, 13)
  acc += mc2.get(GKey::{ a: Color::Red, b: 9 }).unwrap_or(0) + mi2.get(GKey::{ a: 9, b: 9 }).unwrap_or(0)

  // Forward-referenced Map[FwdColor, Int]
  let fm : Map[FwdColor, Int] = Map::new()
  fm.set(FwdColor::Magenta, 19)
  let fh = FwdMapHolder::{ m: fm }
  acc += read_fwd_map(fh, FwdColor::Magenta)

  // Tuple vmap non-collision: Map[(A, Int, Int), Int] vs Map[(A__Int, Int), Int]
  let tm3 : Map[(A, Int, Int), Int] = Map::new()
  tm3.set((A::A1, 1, 2), 31)
  tm3.set((A::A2, 3, 4), 41)
  let tm2 : Map[(A__Int, Int), Int] = Map::new()
  tm2.set((A__Int::B1, 2), 51)
  tm2.set((A__Int::B2, 4), 61)
  acc += tm3.get((A::A1, 1, 2)).unwrap_or(0) + tm2.get((A__Int::B2, 4)).unwrap_or(0)

  // 446 + 4 + 3 + 11 + 13 + 19 + (31 + 61) = 588
  acc
}

fn score_gen_unit[T](g : GenUnit[T]) -> Int {
  match g {
    GenUnit::U1 => 3
    GenUnit::U2 => 6
  }
}

fn test_result_and_gen_unit() -> Int {
  let r_ok : Result[Color, Int] = Ok(Color::Blue)
  let r_err : Result[Int, Color] = Err(Color::Green)
  let mut acc = match r_ok {
    Ok(c) => color_code(c)
    Err(n) => n
  }
  acc += match r_err {
    Ok(n) => n
    Err(c) => color_code(c)
  }
  let g1 : GenUnit[Int] = GenUnit::U1
  let g2 : GenUnit[String] = GenUnit::U2
  let gs : Array[GenUnit[Int]] = [g1]
  acc += score_gen_unit(gs[0]) + score_gen_unit(g2)
  // 30 + 20 + 3 + 6 = 59
  acc
}

fn test_dyn_trait() -> Int {
  let d1 : dyn Label = Color::Red
  let d2 : dyn Label = Color::Green
  let d3 : dyn Label = Color::Blue
  let arr : Array[dyn Label] = [d1, d2, d3]
  let mut total = 0
  for item in arr {
    total += item.label().length()
  }
  let od : Option[dyn Label] = Some(Color::Green)
  let extra = match od {
    Some(x) => x.label().length()
    None => 0
  }
  // (3 + 5 + 4) + 5 = 17
  total + extra
}

pub fn main(world : World) -> Int {
  let r1 = test_basic_and_jtbl()
  let r2 = test_option_niche()
  let r3 = test_containers_and_eq()
  let r4 = test_maps_and_gkey()
  let r5 = test_dyn_trait()
  let r6 = test_flat_tok_arrays()
  let r7 = test_result_and_gen_unit()
  io_println(
    world,
    "p89_core ok r1=" + r1.to_string() +
      " r2=" + r2.to_string() +
      " r3=" + r3.to_string() +
      " r4=" + r4.to_string() +
      " r5=" + r5.to_string() +
      " r6=" + r6.to_string() +
      " r7=" + r7.to_string(),
  )
  0
}
EOF

EXP_CORE="p89_core ok r1=103 r2=225 r3=256 r4=588 r5=17 r6=180 r7=59"

# 1a. Native dev
OUT_DEV=$("$PIONC" run "$TMP_DIR/p89_core.pion")
echo "p89_unit_enum core dev -> $OUT_DEV"
if [ "$OUT_DEV" != "$EXP_CORE" ]; then
  echo "FAIL: p89_core dev mismatch (expected '$EXP_CORE')" >&2
  exit 1
fi

# 1b. Native release
OUT_REL=$("$PIONC" run --release "$TMP_DIR/p89_core.pion")
echo "p89_unit_enum core release -> $OUT_REL"
if [ "$OUT_REL" != "$EXP_CORE" ]; then
  echo "FAIL: p89_core release mismatch (expected '$EXP_CORE')" >&2
  exit 1
fi

# 1c. SSA audit
"$PIONC" build --release --emit-ssa "$TMP_DIR/p89_core.ssa" "$TMP_DIR/p89_core.pion"
python3 -S - "$TMP_DIR/p89_core.ssa" <<'SSA_EOF'
import sys
ssa = open(sys.argv[1]).read()
assert "$pion_enum_u_Color_" not in ssa, "unexpected static $pion_enum_u_Color_ hdr"
assert "$pion_enum_u_Day_" not in ssa, "unexpected static $pion_enum_u_Day_ hdr"
assert "$pion_drop_enum_Color" not in ssa, "unexpected $pion_drop_enum_Color"
assert "$pion_drop_enum_Day" not in ssa, "unexpected $pion_drop_enum_Day"
def body(name):
    return next(f.split('\n}', 1)[0] for f in ssa.split('function ') if f.startswith('w $pion_fn_' + name + '('))
day = body("day_num")
assert "@lut_hit" in day and "jtbl " not in day, day
assert any('section ".rodata"' in line and 'align 4 { w 1, w 2, w 3, w 4, w 5, w 6, w 7 }' in line for line in ssa.splitlines())
assert "jtbl " in body("day_dynamic"), "dynamic Day arm must keep jump table"
assert "_ZAInt_ZE" in ssa and "Color_ZE" in ssa, "expected distinct GKey[Int] and GKey[Color] vmap symbols"
assert "$pion_enum_u_GenUnit_M2_U1_hdr" in ssa, "generic unit-like enum GenUnit[T] must remain boxed"
SSA_EOF
echo "p89_unit_enum core SSA audit -> OK"

# 1d. Negative type-check: non-generic unit enum with extra type args `Color[Int]` must be rejected
cat > "$TMP_DIR/p89_neg.pion" <<'EOF'
enum Color {
  Red
  Green
}

pub fn bad(c : Color[Int]) -> Int {
  match c {
    Color::Red => 1
    Color::Green => 2
  }
}
EOF
set +e
NEG_OUT=$("$PIONC" check --json "$TMP_DIR/p89_neg.pion")
NEG_RC=$?
set -e
if [ "$NEG_RC" -eq 0 ] || ! printf '%s' "$NEG_OUT" | grep -q 'E_ARITY_MISMATCH'; then
  echo "FAIL: expected E_ARITY_MISMATCH for Color[Int], got rc=$NEG_RC out=$NEG_OUT" >&2
  exit 1
fi
echo "p89_unit_enum negative Color[Int] check -> OK"

# 1e. ASan / LSan
CC_BIN="${CC:-cc}"
UNAME_S="$(uname -s)"
if [ "$UNAME_S" = "Darwin" ]; then
  ASAN_OPTS="detect_leaks=0:halt_on_error=1"
else
  ASAN_OPTS="detect_leaks=1:halt_on_error=1"
fi

if CC="$CC_BIN" sh "$ROOT_DIR/scripts/san-rt.sh" address "$TMP_DIR/libpionrt_asan.a"; then
  PION_CACHE_DIR="$CAS_DIR/asan" "$PIONC" build --release --emit-obj "$TMP_DIR/p89_core.o" "$TMP_DIR/p89_core.pion"
  "$CC_BIN" -fsanitize=address "$TMP_DIR/p89_core.o" "$TMP_DIR/libpionrt_asan.a" -lm -lpthread -o "$TMP_DIR/p89_core_asan"
  OUT_ASAN=$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/p89_core_asan")
  echo "p89_unit_enum core ASan ($UNAME_S) -> $OUT_ASAN"
  if [ "$OUT_ASAN" != "$EXP_CORE" ]; then
    echo "FAIL: p89_core ASan mismatch (expected '$EXP_CORE')" >&2
    exit 1
  fi
else
  echo "FAIL: cc -fsanitize=address unavailable; ASan verification required" >&2
  exit 1
fi

# 1f. Wasm32
if command -v node >/dev/null 2>&1; then
  "$PIONC" build --release --target wasm32 -o "$TMP_DIR/p89_core.wasm" "$TMP_DIR/p89_core.pion"
  OUT_WASM="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/p89_core.wasm")"
  echo "p89_unit_enum core Wasm32 -> $OUT_WASM"
  if [ "$OUT_WASM" != "$EXP_CORE" ]; then
    echo "FAIL: p89_core Wasm32 mismatch (expected '$EXP_CORE')" >&2
    exit 1
  fi
fi

# =====================================================================
# Part 2: Concurrency (Channel[Color], Channel[Option[Color]],
#         Mutex[Color], Mutex[Map[Color, Int]], scope/spawn capture)
# =====================================================================
cat > "$TMP_DIR/p89_mt.pion" <<'EOF'
enum Color {
  Red
  Green
  Blue
}

fn color_val(c : Color) -> Int {
  match c {
    Color::Red => 1
    Color::Green => 2
    Color::Blue => 3
  }
}

pub fn main(world : World) -> Int {
  let ch : Channel[Color] = Channel::new(8)
  let och : Channel[Option[Color]] = Channel::new(8)
  let mx : Mutex[Color] = Mutex::new(Color::Red)
  let mm : Mutex[Map[Color, Int]] = Mutex::new(Map::new())
  let cap_c = Color::Blue
  let cap_o : Option[Color] = Some(Color::Green)

  scope(world, fn(s : Scope) -> Unit {
    spawn(s, fn() -> Unit {
      let _ = ch.send(Color::Red)
      let _ = ch.send(cap_c)
      let _ = och.send(None)
      let _ = och.send(cap_o)
      mx.set(Color::Green)
      mm.with_lock(fn(m : Map[Color, Int]) -> Unit {
        m.set(Color::Red, 10)
        m.set(cap_c, 30)
      })
      ()
    })
    ()
  })
  ch.close()
  och.close()

  let c1 = ch.recv().unwrap_or(Color::Red)
  let c2 = ch.recv().unwrap_or(Color::Red)
  let o1 = och.recv().unwrap_or(Some(Color::Red))
  let o2 = och.recv().unwrap_or(None)
  let mv = mx.lock()
  mx.unlock()
  let msum = mm.with_lock(fn(m : Map[Color, Int]) -> Int {
    m.get(Color::Red).unwrap_or(0) + m.get(Color::Blue).unwrap_or(0)
  })

  let o1v = match o1 {
    None => 5
    Some(_) => 0
  }
  let o2v = match o2 {
    Some(c) => color_val(c)
    None => 0
  }
  // 1 + 3 + 5 + 2 + 2 + 40 = 53
  let total = color_val(c1) + color_val(c2) + o1v + o2v + color_val(mv) + msum
  io_println(world, "p89_mt ok total=" + total.to_string())
  0
}
EOF

EXP_MT="p89_mt ok total=53"
OUT_MT=$("$PIONC" run --release "$TMP_DIR/p89_mt.pion")
echo "p89_unit_enum mt release -> $OUT_MT"
if [ "$OUT_MT" != "$EXP_MT" ]; then
  echo "FAIL: p89_mt mismatch (expected '$EXP_MT')" >&2
  exit 1
fi
PION_CACHE_DIR="$CAS_DIR/asan_mt" "$PIONC" build --release --emit-obj "$TMP_DIR/p89_mt.o" "$TMP_DIR/p89_mt.pion"
"$CC_BIN" -fsanitize=address "$TMP_DIR/p89_mt.o" "$TMP_DIR/libpionrt_asan.a" -lm -lpthread -o "$TMP_DIR/p89_mt_asan"
OUT_MT_ASAN=$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/p89_mt_asan")
echo "p89_unit_enum mt ASan -> $OUT_MT_ASAN"
if [ "$OUT_MT_ASAN" != "$EXP_MT" ]; then
  echo "FAIL: p89_mt ASan mismatch (expected '$EXP_MT')" >&2
  exit 1
fi

# =====================================================================
# Part 3: Cross-package (dev + release + ASan):
#   - Same-name opposite-representation enum (`app::Color` unit vs `colorlib::Color` payload)
#     passed into `colorlib::same[T](a : T, b : T)`
#   - Cross-package `pub extern "C" fn` returning & taking `Tone` and `Option[Tone]`
#   - Transitive 3-package chain `colorapp -> colorlib -> basepkg` (colorapp does NOT import basepkg)
#   - Multi-file forward-ref `Map[Tone, Int]` across files in `colorlib`
# =====================================================================
mkdir -p "$TMP_DIR/xpkg/base/src" "$TMP_DIR/xpkg/lib/src" "$TMP_DIR/xpkg/app/src"

cat > "$TMP_DIR/xpkg/base/pion.toml" <<'EOF'
[package]
name = "basepkg"
version = "0.1.0"
EOF
cat > "$TMP_DIR/xpkg/base/src/lib.pion" <<'EOF'
#derive(Eq)
pub enum BaseKind {
  Alpha
  Beta
  Gamma
}

pub fn base_code(k : BaseKind) -> Int {
  match k {
    BaseKind::Alpha => 11
    BaseKind::Beta => 22
    BaseKind::Gamma => 33
  }
}
EOF

cat > "$TMP_DIR/xpkg/lib/pion.toml" <<'EOF'
[package]
name = "colorlib"
version = "0.1.0"

[dependencies]
basepkg = { path = "../base" }
EOF
# File 1 (alphabetically before lib.pion): forward-references Tone in Map[Tone, Int]!
cat > "$TMP_DIR/xpkg/lib/src/a_fwd.pion" <<'EOF'
pub fn fwd_map_lookup(m : Map[Tone, Int], k : Tone) -> Int {
  m.get(k).unwrap_or(0)
}
EOF
cat > "$TMP_DIR/xpkg/lib/src/lib.pion" <<'EOF'
import "basepkg"

#derive(Eq)
pub enum Tone {
  Low
  Mid
  High
}

// Intentionally shares the name `Color` with `colorapp::Color`, but carries a payload (BOXED)!
#derive(Eq)
pub enum Color {
  Rgb(Int, Int, Int)
  Empty
}

#derive(Eq)
pub struct Spec {
  tone : Tone
  tag : Int
}

pub struct OptSpec {
  tone : Tone
  alt : Option[Tone]
}

pub fn same[T](a : T, b : T) -> Bool {
  a == b
}

pub fn make_tone(n : Int) -> Tone {
  if n == 0 {
    Tone::Low
  } else if n == 1 {
    Tone::Mid
  } else {
    Tone::High
  }
}

pub fn make_opt(flag : Bool) -> Option[Tone] {
  if flag {
    Some(Tone::High)
  } else {
    None
  }
}

pub fn tone_score(t : Tone) -> Int {
  match t {
    Tone::Low => 1
    Tone::Mid => 2
    Tone::High => 3
  }
}

pub extern "C" fn c_mk_tone(n : Int) -> Tone = "p89_c_mk_tone" {
  make_tone(n)
}

pub extern "C" fn c_mk_opt_tone(flag : Int) -> Option[Tone] = "p89_c_mk_opt_tone" {
  if flag != 0 {
    Some(Tone::Mid)
  } else {
    None
  }
}

pub extern "C" fn c_score_opt_tone(ot : Option[Tone]) -> Int = "p89_c_score_opt_tone" {
  match ot {
    Some(t) => tone_score(t)
    None => 100
  }
}

// Re-export transitive basepkg::BaseKind values without colorapp importing basepkg
pub fn get_base_kind() -> basepkg::BaseKind {
  basepkg::BaseKind::Gamma
}

pub fn get_base_opt(flag : Bool) -> Option[basepkg::BaseKind] {
  if flag {
    Some(basepkg::BaseKind::Beta)
  } else {
    None
  }
}

pub fn score_base(k : basepkg::BaseKind) -> Int {
  basepkg::base_code(k)
}
EOF

cat > "$TMP_DIR/xpkg/app/pion.toml" <<'EOF'
[package]
name = "colorapp"
version = "0.1.0"

[dependencies]
colorlib = { path = "../lib" }
EOF
cat > "$TMP_DIR/xpkg/app/src/main.pion" <<'EOF'
import "colorlib"

// Unboxed unit enum with the EXACT SAME NAME as colorlib's boxed `Color`!
#derive(Eq)
enum Color {
  Red
  Green
  Blue
}

// Nested local unboxed `Color` inside `#derive(Eq)` struct passed to `colorlib::same[T]`!
#derive(Eq)
struct Item {
  color : Color
  tag : Int
}

fn app_id[T](x : T) -> T {
  x
}

pub fn main(world : World) -> Int {
  let t0 = colorlib::make_tone(0)
  let t1 = colorlib::make_tone(1)
  let t2 = colorlib::Tone::High
  let o1 = colorlib::make_opt(true)
  let o2 = colorlib::make_opt(false)
  let s1 = colorlib::Spec::{ tone: t1, tag: 7 }
  let s2 = colorlib::Spec::{ tone: colorlib::Tone::Mid, tag: 7 }
  let os = colorlib::OptSpec::{ tone: t1, alt: o1 }
  let mut acc = colorlib::tone_score(t0) + colorlib::tone_score(t1) + colorlib::tone_score(t2)
  if s1 == s2 && os.tone == colorlib::Tone::Mid {
    acc += 10
  }
  acc += match o1 {
    Some(colorlib::Tone::High) => 20
    _ => 0
  }
  acc += match o2 {
    None => 5
    Some(_) => 0
  }
  let m : Map[colorlib::Tone, Int] = Map::new()
  m.set(colorlib::Tone::Low, 7)
  m.set(colorlib::Tone::High, 13)
  acc += colorlib::fwd_map_lookup(m, t0) + m.get(t2).unwrap_or(0)

  // 1) Cross-pkg generic `colorlib::same[T]` with unboxed `app::Color`, boxed `colorlib::Color`,
  //    and `#derive(Eq)` struct `Item` containing nested local unboxed `Color`!
  if colorlib::same(Color::Red, Color::Red) && !colorlib::same(Color::Red, Color::Blue) {
    acc += 100
  }
  if colorlib::same(colorlib::Color::Rgb(1, 2, 3), colorlib::Color::Rgb(1, 2, 3)) &&
    !colorlib::same(colorlib::Color::Rgb(1, 2, 3), colorlib::Color::Empty) {
    acc += 200
  }
  if colorlib::same(Item::{ color: Color::Red, tag: 1 }, Item::{ color: Color::Red, tag: 1 }) &&
    !colorlib::same(Item::{ color: Color::Red, tag: 1 }, Item::{ color: Color::Blue, tag: 1 }) {
    acc += 300
  }

  // 2) Cross-pkg `pub extern "C" fn` returning & accepting Tone / Option[Tone] (also discard return!)
  let _ = unsafe { colorlib::c_mk_tone(2) }
  let _ = unsafe { colorlib::c_mk_opt_tone(1) }
  let ct = unsafe { colorlib::c_mk_tone(1) }
  let cot1 = unsafe { colorlib::c_mk_opt_tone(1) }
  let cot0 = unsafe { colorlib::c_mk_opt_tone(0) }
  acc += colorlib::tone_score(ct) + unsafe { colorlib::c_score_opt_tone(cot1) } + unsafe { colorlib::c_score_opt_tone(cot0) }

  // 3) Transitive A -> B -> C (colorapp does NOT import basepkg!)
  let bk = colorlib::get_base_kind()
  let bo = colorlib::get_base_opt(true)
  let b_arr = [bk]
  let bk2 = app_id(b_arr[0])
  acc += colorlib::score_base(bk2)
  acc += match bo {
    Some(k) => colorlib::score_base(k)
    None => 0
  }

  // 61 + 100 + 200 + 300 + (2 + 2 + 100) + (33 + 22) = 820
  io_println(world, "p89_xpkg ok acc=" + acc.to_string())
  0
}
EOF

EXP_XPKG="p89_xpkg ok acc=820"
OUT_XPKG_DEV=$("$PIONC" run "$TMP_DIR/xpkg/app")
echo "p89_unit_enum xpkg dev -> $OUT_XPKG_DEV"
if [ "$OUT_XPKG_DEV" != "$EXP_XPKG" ]; then
  echo "FAIL: p89_xpkg dev mismatch (expected '$EXP_XPKG')" >&2
  exit 1
fi
OUT_XPKG_REL=$("$PIONC" run --release "$TMP_DIR/xpkg/app")
echo "p89_unit_enum xpkg release -> $OUT_XPKG_REL"
if [ "$OUT_XPKG_REL" != "$EXP_XPKG" ]; then
  echo "FAIL: p89_xpkg release mismatch (expected '$EXP_XPKG')" >&2
  exit 1
fi

# Cross-pkg ASan/LSan (links all 3 packages + ASan runtime)
PION_CACHE_DIR="$CAS_DIR/asan_xpkg" "$PIONC" build --release --emit-staticlib "$TMP_DIR/libp89_xpkg.a" "$TMP_DIR/xpkg/app"
"$CC_BIN" -fsanitize=address -Wl,--whole-archive "$TMP_DIR/libp89_xpkg.a" -Wl,--no-whole-archive "$TMP_DIR/libpionrt_asan.a" -lm -lpthread -o "$TMP_DIR/p89_xpkg_asan" 2>/dev/null \
  || "$CC_BIN" -fsanitize=address -Wl,-force_load,"$TMP_DIR/libp89_xpkg.a" "$TMP_DIR/libpionrt_asan.a" -lm -lpthread -o "$TMP_DIR/p89_xpkg_asan"
OUT_XPKG_ASAN=$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/p89_xpkg_asan")
echo "p89_unit_enum xpkg ASan -> $OUT_XPKG_ASAN"
if [ "$OUT_XPKG_ASAN" != "$EXP_XPKG" ]; then
  echo "FAIL: p89_xpkg ASan mismatch (expected '$EXP_XPKG')" >&2
  exit 1
fi

# C host round-trip against `pub extern "C" fn` (`p89_c_mk_tone`, `p89_c_mk_opt_tone`, `p89_c_score_opt_tone`)
cat > "$TMP_DIR/c_host.c" <<'EOF'
#include <stdint.h>
#include <stdio.h>
extern int64_t p89_c_mk_tone(int32_t n);
extern int64_t p89_c_mk_opt_tone(int32_t flag);
extern int32_t p89_c_score_opt_tone(int64_t ot);

int main(void) {
  int64_t t0 = p89_c_mk_tone(0);
  int64_t t1 = p89_c_mk_tone(1);
  int64_t t2 = p89_c_mk_tone(2);
  int64_t o_none = p89_c_mk_opt_tone(0);
  int64_t o_some = p89_c_mk_opt_tone(1);
  int32_t s_none = p89_c_score_opt_tone(0);
  int32_t s_some = p89_c_score_opt_tone(o_some);
  printf("c_host ok t=%lld,%lld,%lld opt=%lld,%lld score=%d,%d\n",
         (long long)t0, (long long)t1, (long long)t2,
         (long long)o_none, (long long)o_some,
         s_none, s_some);
  return (t0 == 1 && t1 == 2 && t2 == 3 && o_none == 0 && o_some == 2 && s_none == 100 && s_some == 2) ? 0 : 1;
}
EOF
PION_CACHE_DIR="$CAS_DIR/chost" "$PIONC" build --release --emit-staticlib "$TMP_DIR/libp89_lib.a" "$TMP_DIR/xpkg/lib"
"$CC_BIN" -O2 "$TMP_DIR/c_host.c" "$TMP_DIR/libp89_lib.a" "$ROOT_DIR/out/libpionrt.a" -lm -lpthread -o "$TMP_DIR/p89_c_host"
OUT_CHOST=$("$TMP_DIR/p89_c_host")
echo "p89_unit_enum C host -> $OUT_CHOST"
if [ "$OUT_CHOST" != "c_host ok t=1,2,3 opt=0,2 score=100,2" ]; then
  echo "FAIL: p89 C host mismatch: $OUT_CHOST" >&2
  exit 1
fi

# Regression: qualified local generic struct inside monomorphized closure calling erased generic fn/method
# (matches invar/packages/view/src/list_window.pion: Sight[K] + Places[K] + sg.first == k with K=Int)
mkdir -p "$TMP_DIR/qmono/view/src" "$TMP_DIR/qmono/app/src"
cat > "$TMP_DIR/qmono/view/pion.toml" <<'EOF'
[package]
name = "view"
version = "0.1.0"
EOF
cat > "$TMP_DIR/qmono/view/src/lib.pion" <<'EOF'
pub struct Places[K] {
  items : Array[K]
}

pub fn Places::length[K](self : Places[K]) -> Int {
  self.items.length()
}

pub fn Places::key[K](self : Places[K], idx : Int) -> K {
  self.items[idx]
}

pub struct Sight[K] {
  first : K
  last : K
  whole : Option[K]
}

pub struct RefBox[T] {
  mut v : T
}

pub fn sight_counted[K](all : Places[K]) -> Option[Sight[K]] {
  if all.length() == 0 {
    None
  } else {
    let f = all.key(0)
    let l = all.key(all.length() - 1)
    Some(Sight::{ first: f, last: l, whole: Some(f) })
  }
}

pub fn opt_eq[K](a : Option[K], b : Option[K]) -> Bool {
  match a {
    None =>
      match b {
        None => true
        Some(_) => false
      }
    Some(x) =>
      match b {
        None => false
        Some(y) => x == y
      }
  }
}

pub struct ListPlace[K] {
  all : Places[K]
  fading : RefBox[Option[(K, Double)]]
}

pub fn make_sight_fn[K](lp : ListPlace[K]) -> () -> Option[Sight[K]] {
  let all = lp.all
  let fading = lp.fading
  fn() -> Option[Sight[K]] {
    match sight_counted(all) {
      Some(sg) =>
        match fading.v {
          Some(fd) if all.length() >= 2 => {
            let k = fd.0
            let over = all.key(all.length() - 2)
            Some(Sight::{
              ..sg,
              first: if sg.first == k { over } else { sg.first },
              last: if sg.last == k { over } else { sg.last },
              whole: if opt_eq(sg.whole, Some(k)) { Some(over) } else { sg.whole },
            })
          }
          _ => Some(sg)
        }
      other => other
    }
  }
}

pub fn run_window[K](lp : ListPlace[K]) -> Option[Sight[K]] {
  let f = make_sight_fn(lp)
  f()
}
EOF
cat > "$TMP_DIR/qmono/app/pion.toml" <<'EOF'
[package]
name = "qapp"
version = "0.1.0"

[dependencies]
view = { path = "../view" }
EOF
cat > "$TMP_DIR/qmono/app/src/main.pion" <<'EOF'
import "view"

pub fn main(world : World) -> Int {
  let lp = view::ListPlace::{
    all: view::Places::{ items: [10, 20, 30] },
    fading: view::RefBox::{ v: Some((10, 1.5)) },
  }
  let res = view::run_window(lp)
  let out1 = match res {
    Some(sg) => {
      let w = match sg.whole {
        Some(x) => x.to_string()
        None => "none"
      }
      "first=" + sg.first.to_string() + " last=" + sg.last.to_string() + " whole=" + w
    }
    None => "none"
  }
  let lp_d = view::ListPlace::{
    all: view::Places::{ items: [0.0, 2.5, 3.5] },
    fading: view::RefBox::{ v: Some((-0.0, 1.5)) },
  }
  let res_d = view::run_window(lp_d)
  let out2 = match res_d {
    Some(sg) => {
      let w = match sg.whole {
        Some(x) => x.to_string()
        None => "none"
      }
      "dfirst=" + sg.first.to_string() + " dlast=" + sg.last.to_string() + " dwhole=" + w
    }
    None => "none"
  }
  io_println(world, "qmono ok " + out1 + " " + out2)
  0
}
EOF
EXP_QMONO="qmono ok first=20 last=30 whole=20 dfirst=2.5 dlast=3.5 dwhole=2.5"
OUT_QMONO_DEV=$("$PIONC" run "$TMP_DIR/qmono/app")
echo "p89_unit_enum qmono dev -> $OUT_QMONO_DEV"
if [ "$OUT_QMONO_DEV" != "$EXP_QMONO" ]; then
  echo "FAIL: p89 qmono dev mismatch: $OUT_QMONO_DEV" >&2
  exit 1
fi
OUT_QMONO_REL=$("$PIONC" run --release "$TMP_DIR/qmono/app")
echo "p89_unit_enum qmono release -> $OUT_QMONO_REL"
if [ "$OUT_QMONO_REL" != "$EXP_QMONO" ]; then
  echo "FAIL: p89 qmono release mismatch: $OUT_QMONO_REL" >&2
  exit 1
fi

# Package constants and functions can share a name with a result variant.
mkdir -p "$TMP_DIR/names/dep/src" "$TMP_DIR/names/app/src"
cat > "$TMP_DIR/names/dep/pion.toml" <<'EOF'
[package]
name = "palette"
version = "0.1.0"
EOF
cat > "$TMP_DIR/names/dep/src/lib.pion" <<'EOF'
pub enum Color { Red, Green, Blue }
pub let Red : Color = Color::Green
pub let Blue : Color = pick()
fn pick() -> Color { Color::Red }
pub fn local() -> Color { Red }
pub enum Boxed[T] { Wrap(T), Empty }
pub fn Wrap(_x : Int) -> Boxed[Int] { Boxed::Empty }
EOF
cat > "$TMP_DIR/names/app/pion.toml" <<'EOF'
[package]
name = "paint"
version = "0.1.0"
[dependencies]
palette = { path = "../dep" }
EOF
cat > "$TMP_DIR/names/app/src/main.pion" <<'EOF'
import "palette" as dep

let table : ImmArray[dep::Color] = [dep::Red, dep::Blue, dep::Color::Blue]

fn code(c : dep::Color) -> Int {
  match c { dep::Color::Red => 1, dep::Color::Green => 2, dep::Color::Blue => 3 }
}

pub fn main(world : World) -> Int {
  let a = code(dep::Red) * 100 + code(dep::Color::Red) * 10 + code(dep::local())
  let b = code(table[0]) * 100 + code(table[1]) * 10 + code(table[2])
  let c = match dep::Wrap(5) { dep::Boxed::Wrap(x) => x, dep::Boxed::Empty => 0 }
  let d : dep::Boxed[Int] = dep::Boxed::Wrap(7)
  let e = match d { dep::Boxed::Wrap(x) => x, dep::Boxed::Empty => 0 }
  io_println(world, a.to_string() + "/" + b.to_string() + "/" + c.to_string() + "/" + e.to_string())
  0
}
EOF
for mode in dev release; do
  flag=
  if [ "$mode" = release ]; then flag=--release; fi
  "$PIONC" build $flag -o "$TMP_DIR/names_$mode" "$TMP_DIR/names/app"
  result=$("$TMP_DIR/names_$mode")
  echo "p89_unit_enum names native $mode -> $result"
  test "$result" = "212/213/0/7"
  if command -v node >/dev/null 2>&1; then
    "$PIONC" build $flag --target wasm32 -o "$TMP_DIR/names_$mode.wasm" "$TMP_DIR/names/app"
    result=$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/names_$mode.wasm")
    echo "p89_unit_enum names wasm32 $mode -> $result"
    test "$result" = "212/213/0/7"
  fi
done

# =====================================================================
# Part 4 (Wave AA3): canonical drop functions across units and packages.
#   - Non-generic structs and niche enums drop through file-local
#     `$pion_drop_slots_<key>` helpers (no `$pion_drop_struct_*` symbol).
#   - An all-non-RC payload tagged enum (`Shape`) allocates with drop_fn 0.
#   - A tagged enum with exactly one RC variant (`Msg`) keeps its exported
#     `$pion_drop_enum_Msg`, which a sibling unit references.
#   - Cold producer / hot consumer (unit mode: a manifest-less multi-file
#     package compiles one object per file): editing only `b_use.pion` reuses
#     the cached `a_types.pion` unit object, and the recompiled consumer links
#     against the `$pion_drop_enum_Msg` that object exports.
#   - Cross-package (`aa3app -> aa3lib`) whole-package build, release, ASan
#     and Wasm32.
# =====================================================================
mkdir -p "$TMP_DIR/aa3/lib/src" "$TMP_DIR/aa3/app/src" "$TMP_DIR/aa3/units"
cat > "$TMP_DIR/aa3/lib/pion.toml" <<'EOF'
[package]
name = "aa3lib"
version = "0.1.0"
EOF
cat > "$TMP_DIR/aa3/lib/src/lib.pion" <<'EOF'
pub struct LPair {
  a : String
  b : String
}

pub enum LMsg {
  LPing(Int)
  LText(String)
  LQuit
}

pub enum LShape {
  LCircle(Int)
  LRect(Int, Int)
  LEmpty
}

pub enum LTree {
  LLeaf
  LNode(LTree, LTree)
}

pub fn mk_ltree(d : Int) -> LTree {
  if d == 0 { LTree::LLeaf } else { LTree::LNode(mk_ltree(d - 1), mk_ltree(d - 1)) }
}

pub fn lcount(t : LTree) -> Int {
  match t {
    LTree::LLeaf => 1
    LTree::LNode(l, r) => lcount(l) + lcount(r)
  }
}

pub fn lpair_len(p : LPair) -> Int {
  p.a.length() + p.b.length()
}

pub fn lmsg_len(m : LMsg) -> Int {
  match m {
    LMsg::LPing(n) => n
    LMsg::LText(s) => s.length()
    LMsg::LQuit => -1
  }
}

pub fn lshape_area(s : LShape) -> Int {
  match s {
    LShape::LCircle(r) => 3 * r * r
    LShape::LRect(w, h) => w * h
    LShape::LEmpty => 0
  }
}
EOF
cat > "$TMP_DIR/aa3/app/pion.toml" <<'EOF'
[package]
name = "aa3app"
version = "0.1.0"

[dependencies]
aa3lib = { path = "../lib" }
EOF
cat > "$TMP_DIR/aa3/units/a_types.pion" <<'EOF'
pub struct Pair {
  a : String
  b : String
}

pub fn mk_pair(a : String, b : String) -> Pair {
  Pair::{ a: a, b: b }
}

pub struct Flat {
  x : Int
  y : Int
}

pub enum Shape {
  Circle(Int)
  Rect(Int, Int)
  Empty
}

pub enum Msg {
  Ping(Int)
  Text(String)
  Quit
}

pub enum Tree {
  Leaf
  Node(Tree, Tree)
}

pub fn mk_tree(d : Int) -> Tree {
  if d == 0 { Leaf } else { Node(mk_tree(d - 1), mk_tree(d - 1)) }
}

pub fn mk_rect(w : Int, h : Int) -> Shape {
  Rect(w, h)
}

pub fn mk_msg(n : Int, s : String) -> Msg {
  if n < 0 { Text(s) } else { Ping(n) }
}

pub fn count(t : Tree) -> Int {
  match t {
    Leaf => 1
    Node(l, r) => count(l) + count(r)
  }
}

pub fn area(s : Shape) -> Int {
  match s {
    Circle(r) => 3 * r * r
    Rect(w, h) => w * h
    Empty => 0
  }
}

pub fn msg_len(m : Msg) -> Int {
  match m {
    Ping(n) => n
    Text(s) => s.length()
    Quit => -1
  }
}
EOF
aa3_write_consumer() {
  cat > "$TMP_DIR/aa3/units/b_use.pion" <<EOF
pub fn hot_k() -> Int {
  $1
}

pub fn use_local() -> Int {
  let shared = mk_tree(4)
  let mut acc = 0
  let mut i = 0
  while i < 50 {
    let both = Node(shared, shared)
    acc = acc + count(both)
    let p = Pair::{ a: "p" + i.to_string(), b: "q" }
    let p2 = Pair::{ a: p.a, b: p.a }
    acc = acc + p2.a.length() + p2.b.length()
    acc = acc + area(Rect(i, hot_k())) + msg_len(Text("t" + i.to_string())) + msg_len(Ping(i))
    let f = Flat::{ x: i, y: hot_k() }
    acc = acc + f.x * f.y
    i = i + 1
  }
  acc + area(Empty) + msg_len(Quit) + 1
}
EOF
}
aa3_write_consumer 1
cat > "$TMP_DIR/aa3/units/main.pion" <<'EOF'
pub fn main(world : World) -> Int {
  io_println(world, "aa3 ok local=" + use_local().to_string())
  0
}
EOF
cat > "$TMP_DIR/aa3/app/src/main.pion" <<'EOF'
import "aa3lib"

pub struct Pair {
  a : String
  b : String
}

pub fn mk_pair(a : String, b : String) -> Pair {
  Pair::{ a: a, b: b }
}

pub fn mk_lmsg(s : String) -> aa3lib::LMsg {
  aa3lib::LMsg::LText(s)
}

pub fn mk_lrect(w : Int, h : Int) -> aa3lib::LShape {
  aa3lib::LShape::LRect(w, h)
}

pub enum Shape {
  Rect(Int, Int)
  Empty
  Unit2
}

pub fn main(world : World) -> Int {
  // Every string is built at runtime (heap, not an immortal literal), so a
  // missing cross-package drop shows up as an LSan leak.
  let mut local = match Rect(2, 5) {
    Rect(w, h) => w * h
    _ => 0
  }
  let mut x = 0
  let mut n = 0
  while n < 10 {
    let p = Pair::{ a: "p" + n.to_string(), b: "q" + n.to_string() }
    local = local + p.a.length() + p.b.length()
    let lp = aa3lib::LPair::{ a: "x" + n.to_string(), b: "yy" + n.to_string() }
    let lm = aa3lib::LMsg::LText("zzz" + n.to_string())
    let ls = aa3lib::LShape::LRect(3, n)
    let lt = aa3lib::LTree::LNode(aa3lib::LTree::LLeaf, aa3lib::mk_ltree(2))
    x = x + aa3lib::lpair_len(lp) + aa3lib::lmsg_len(lm) + aa3lib::lshape_area(ls) + aa3lib::lcount(lt)
    n = n + 1
  }
  io_println(world, "aa3x ok local=" + local.to_string() + " xpkg=" + x.to_string())
  0
}
EOF
# local = 50 * 32 (Node(shared, shared), 16 leaves each) + 3 * sum(1 + digits(i))
#       + sum(i) * (2 * k + 1)
EXP_AA3_K1="aa3 ok local=5695"
EXP_AA3_K2="aa3 ok local=8145"
AA3_CAS="$CAS_DIR/aa3"
OUT_AA3=$(PION_CACHE_DIR="$AA3_CAS" "$PIONC" run "$TMP_DIR/aa3/units")
echo "p89 aa3 cold dev -> $OUT_AA3"
[ "$OUT_AA3" = "$EXP_AA3_K1" ] || { echo "FAIL: aa3 cold dev mismatch (expected '$EXP_AA3_K1')" >&2; exit 1; }
aa3_objs() {
  find "$AA3_CAS" -type f -name '*.o' | sort
}
aa3_objs > "$TMP_DIR/aa3_objs_cold.txt"
[ -s "$TMP_DIR/aa3_objs_cold.txt" ] || { echo "FAIL: aa3 found no unit objects in CAS" >&2; exit 1; }
# Symbol audit over every cached unit object: Native encodes RC slot masks in
# PION_FLAG_DROP_MASK, emitting zero per-type struct / niche / enum / slot drop symbols.
NM_ALL=$(aa3_objs | while read -r o; do nm "$o" 2>/dev/null || true; done)
aa3_nm_dump() {
  cat "$TMP_DIR/aa3_objs_cold.txt" >&2
  printf '%s\n' "$NM_ALL" | grep 'pion_drop_' >&2 || true
}
if printf '%s\n' "$NM_ALL" | grep -Eq 'pion_drop_(struct|enum|slots)_'; then
  aa3_nm_dump
  echo "FAIL: aa3 unexpected native per-type/slot drop symbol under DROP_MASK" >&2
  exit 1
fi
# Hot consumer: only b_use.pion changes; the producer unit object is reused.
aa3_write_consumer 2
OUT_AA3_HOT=$(PION_CACHE_DIR="$AA3_CAS" "$PIONC" run "$TMP_DIR/aa3/units")
echo "p89 aa3 hot consumer dev -> $OUT_AA3_HOT"
[ "$OUT_AA3_HOT" = "$EXP_AA3_K2" ] || { echo "FAIL: aa3 hot consumer mismatch (expected '$EXP_AA3_K2')" >&2; exit 1; }
aa3_objs > "$TMP_DIR/aa3_objs_hot.txt"
comm -13 "$TMP_DIR/aa3_objs_cold.txt" "$TMP_DIR/aa3_objs_hot.txt" > "$TMP_DIR/aa3_objs_new.txt"
[ -s "$TMP_DIR/aa3_objs_new.txt" ] || { echo "FAIL: aa3 hot edit produced no new unit object" >&2; exit 1; }
NM_NEW=$(while read -r o; do nm "$o" 2>/dev/null || true; done < "$TMP_DIR/aa3_objs_new.txt")
if printf '%s\n' "$NM_NEW" | grep -Eq ' T _?pion_fn_mk_tree$'; then
  echo "FAIL: aa3 hot build recompiled the producer unit (expected cached a_types object)" >&2
  exit 1
fi
printf '%s\n' "$NM_NEW" | grep -Eq ' U _?pion_fn_mk_tree$' || { echo "FAIL: aa3 hot consumer must reference cached producer's mk_tree" >&2; exit 1; }
OUT_AA3_REL=$(PION_CACHE_DIR="$AA3_CAS" "$PIONC" run --release "$TMP_DIR/aa3/units")
echo "p89 aa3 hot consumer release -> $OUT_AA3_REL"
[ "$OUT_AA3_REL" = "$EXP_AA3_K2" ] || { echo "FAIL: aa3 release mismatch" >&2; exit 1; }
# Whole-package SSA of the same files: Native uses PION_FLAG_DROP_MASK (0 drop helpers).
"$PIONC" build --release --emit-ssa "$TMP_DIR/aa3_units.ssa" "$TMP_DIR/aa3/units"
python3 -S - "$TMP_DIR/aa3_units.ssa" <<'SSA_EOF'
import re, sys
ssa = open(sys.argv[1]).read()
assert "$pion_drop_struct_" not in ssa, "unexpected $pion_drop_struct_*"
assert "$pion_drop_slots_" not in ssa, "unexpected $pion_drop_slots_*"
assert "$pion_drop_enum_" not in ssa, "unexpected $pion_drop_enum_*"
# `$pion_alloc_uninit(w size, w tag_flags, l drop)` or its compact constructor
# `$pion_box<size / 8>(w tag | drop << 4 | retains << 9, ...)`, its constant-meta
# entry `$pion_box<size / 8>_m<hex>(...)` or its meta-last entry `$pion_box<size / 8>_r(..., w meta)`.
def has_alloc(size, tag_flags, drop):
    if f"$pion_alloc_uninit(w {size}, w {tag_flags}, l {drop})" in ssa:
        return True
    want = (tag_flags & 15) | ((drop if tag_flags & 4096 else 0) << 4)
    metas = [int(d or r) if (d or r) else int(h, 16) for d, h, r in re.findall(rf"\$pion_box{size // 8}(?:\(w (\d+)|_m([0-9a-f]{{4}})\(|_r\([^)\n]*, w (\d+)\))", ssa)]
    return any(m % 512 == want for m in metas)
assert has_alloc(24, 5, 0), "Rect(i, k) must allocate with drop_fn 0"
assert has_alloc(16, 4100, 3), "Pair must use DROP_MASK 3"
assert has_alloc(16, 4101, 3), "Node must use DROP_MASK 3"
assert has_alloc(16, 4101, 2), "Msg::Text must use DROP_MASK 2"
assert has_alloc(16, 5, 0), "Msg::Ping must allocate with drop_fn 0"
SSA_EOF
echo "p89 aa3 SSA audit -> OK"
# Cross-package: app-local Pair / RC-free Shape next to aa3lib's LPair, LMsg
# (one RC variant), RC-free LShape and niche LTree.
# local = 10 + 10 * (2 + 2); xpkg = sum over n < 10 of (2 + 3) + 4 + 3n + 5 = 275
EXP_AA3_X="aa3x ok local=50 xpkg=275"
OUT_AA3_X=$(PION_CACHE_DIR="$CAS_DIR/aa3x" "$PIONC" run "$TMP_DIR/aa3/app")
echo "p89 aa3 xpkg dev -> $OUT_AA3_X"
[ "$OUT_AA3_X" = "$EXP_AA3_X" ] || { echo "FAIL: aa3 xpkg dev mismatch (expected '$EXP_AA3_X')" >&2; exit 1; }
OUT_AA3_XR=$("$PIONC" run --release "$TMP_DIR/aa3/app")
echo "p89 aa3 xpkg release -> $OUT_AA3_XR"
[ "$OUT_AA3_XR" = "$EXP_AA3_X" ] || { echo "FAIL: aa3 xpkg release mismatch" >&2; exit 1; }
# Manifest builds compile one object per package: audit their symbols (0 native drop helpers).
NM_X=$(find "$CAS_DIR/aa3x" -type f -name '*.o' | while read -r o; do nm "$o" 2>/dev/null || true; done)
if printf '%s\n' "$NM_X" | grep -Eq 'pion_drop_(struct|enum|slots)_'; then
  printf '%s\n' "$NM_X" | grep 'pion_drop_' >&2
  echo "FAIL: aa3 xpkg unexpected native per-type/slot drop symbol under DROP_MASK" >&2
  exit 1
fi
echo "p89 aa3 xpkg symbol audit -> OK"
# aa3app's own allocation sites (whole-workspace SSA via the Wasm32 path, which
# supports --emit-ssa for manifest builds): drop operand of every constructor.
"$PIONC" build --release --target wasm32 --emit-ssa "$TMP_DIR/aa3x_wasm.ssa" -o "$TMP_DIR/aa3x_ssa.wasm" "$TMP_DIR/aa3/app"
python3 -S - "$TMP_DIR/aa3x_wasm.ssa" <<'SSA_EOF'
import re, sys
ssa = open(sys.argv[1]).read()
bodies = []
for fn in ("main", "mk_pair", "mk_lmsg", "mk_lrect"):
    m = re.search(rf"function [^\n]*\$[A-Za-z0-9_]*aa3app[A-Za-z0-9_]*{fn}\(.*?\n\}}", ssa, re.S)
    assert m, f"aa3app {fn} not found"
    bodies.append(m.group(0))
body = "\n".join(bodies)
# Every constructor is one `$__pion_rtw2_box<n>(w meta, ...)`: tag = meta & 15, drop slot mask (meta >> 4) & (2^n - 1).
boxes = [(int(n), int(m) & 15, (int(m) >> 4) & ((1 << int(n)) - 1)) for n, m in re.findall(r"\$__pion_rtw2_box([1-5])\(w (\d+),", body)]
print("aa3app box (slots, tag, drop mask):", sorted(set(boxes)))
assert "$pion_alloc_uninit" not in body and "w_box" not in body, "aa3app constructors must use $__pion_rtw2_box<n>"
assert (2, 4, 3) in boxes, "Pair (mk_pair, slots {0, 1}) must drop mask 3"
assert (2, 5, 3) in boxes, "LNode (niche, slots {0, 1}) must drop mask 3"
assert (2, 5, 2) in boxes, "LText must drop its String payload slot (mask 2)"
assert (3, 5, 0) in boxes, "RC-free LRect(3, n) must carry no drop mask"
assert "drop_struct" not in body and "$pion_drop_slots_" not in body, "unexpected drop function operand"
SSA_EOF
echo "p89 aa3 xpkg app SSA constructor drop masks -> OK"
PION_CACHE_DIR="$CAS_DIR/asan_aa3" "$PIONC" build --release --emit-staticlib "$TMP_DIR/libp89_aa3.a" "$TMP_DIR/aa3/app"
"$CC_BIN" -fsanitize=address -Wl,--whole-archive "$TMP_DIR/libp89_aa3.a" -Wl,--no-whole-archive "$TMP_DIR/libpionrt_asan.a" -lm -lpthread -o "$TMP_DIR/p89_aa3_asan" 2>/dev/null \
  || "$CC_BIN" -fsanitize=address -Wl,-force_load,"$TMP_DIR/libp89_aa3.a" "$TMP_DIR/libpionrt_asan.a" -lm -lpthread -o "$TMP_DIR/p89_aa3_asan"
OUT_AA3_ASAN=$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/p89_aa3_asan")
echo "p89 aa3 ASan -> $OUT_AA3_ASAN"
[ "$OUT_AA3_ASAN" = "$EXP_AA3_X" ] || { echo "FAIL: aa3 ASan mismatch" >&2; exit 1; }
PION_CACHE_DIR="$CAS_DIR/asan_aa3u" "$PIONC" build --release --emit-obj "$TMP_DIR/aa3_units.o" "$TMP_DIR/aa3/units"
"$CC_BIN" -fsanitize=address "$TMP_DIR/aa3_units.o" "$TMP_DIR/libpionrt_asan.a" -lm -lpthread -o "$TMP_DIR/aa3_units_asan"
OUT_AA3_UASAN=$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/aa3_units_asan")
echo "p89 aa3 units ASan -> $OUT_AA3_UASAN"
[ "$OUT_AA3_UASAN" = "$EXP_AA3_K2" ] || { echo "FAIL: aa3 units ASan mismatch" >&2; exit 1; }
if command -v node >/dev/null 2>&1; then
  "$PIONC" build --release --target wasm32 -o "$TMP_DIR/aa3u.wasm" "$TMP_DIR/aa3/units"
  OUT_AA3_WASM="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/aa3u.wasm")"
  echo "p89 aa3 units Wasm32 -> $OUT_AA3_WASM"
  [ "$OUT_AA3_WASM" = "$EXP_AA3_K2" ] || { echo "FAIL: aa3 units Wasm32 mismatch" >&2; exit 1; }
  "$PIONC" build --release --target wasm32 -o "$TMP_DIR/aa3x.wasm" "$TMP_DIR/aa3/app"
  OUT_AA3_XWASM="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/aa3x.wasm")"
  echo "p89 aa3 xpkg Wasm32 -> $OUT_AA3_XWASM"
  [ "$OUT_AA3_XWASM" = "$EXP_AA3_X" ] || { echo "FAIL: aa3 xpkg Wasm32 mismatch" >&2; exit 1; }
fi

# =====================================================================
# Part 5 (Wave AA3 review): wide slot sets and shadowed `None`.
#   - A struct whose only RC field sits at slot 4016 must emit a short
#     `$pion_drop_slots_w_<hash>` helper (QBE's ELF / Mach-O writers abort on
#     symbol names over 1024 bytes) and still release the field.
#   - A parameter named `None` is a live value: `Holder::{ value: None }`
#     must keep its drop function (no leak under LSan).
# =====================================================================
python3 -S - "$TMP_DIR/aa3_wide.pion" <<'GEN_EOF'
import sys
n = 4016
fields = "".join(f"  f{i} : Int\n" for i in range(n))
inits = ", ".join(f"f{i}: k" for i in range(n))
src = f"""pub struct Wide {{
{fields}  s : String
  tail : Int
}}

pub fn mk_wide(k : Int) -> Wide {{
  Wide::{{ {inits}, s: "w" + k.to_string(), tail: k }}
}}

pub struct Holder {{
  value : String
}}

pub fn keep(None : String) -> Holder {{
  Holder::{{ value: None }}
}}

pub struct OHolder {{
  value : Option[String]
}}

pub fn keep_opt(None : Option[String]) -> OHolder {{
  OHolder::{{ value: None }}
}}

pub fn real_none() -> OHolder {{
  OHolder::{{ value: None }}
}}

pub fn main(world : World) -> Int {{
  let mut acc = 0
  let mut k = 0
  while k < 20 {{
    let w = mk_wide(k)
    acc = acc + w.s.length() + w.f4015 + w.tail
    let h = keep("h" + k.to_string())
    acc = acc + h.value.length()
    let o = keep_opt(Some("o" + k.to_string()))
    acc = acc + match o.value {{
      Some(v) => v.length()
      None => 0
    }}
    acc = acc + match real_none().value {{
      Some(_) => 1000
      None => 0
    }}
    k = k + 1
  }}
  io_println(world, "aa3 wide ok acc=" + acc.to_string())
  0
}}
"""
open(sys.argv[1], "w").write(src)
GEN_EOF
# acc = sum over k < 20 of 3 * (1 + digits(k)) + 2k = 3 * 50 + 380 = 530
EXP_AA3_WIDE="aa3 wide ok acc=530"
"$PIONC" build --emit-ssa "$TMP_DIR/aa3_wide.ssa" -o "$TMP_DIR/aa3_wide_dev" "$TMP_DIR/aa3_wide.pion"
python3 -S - "$TMP_DIR/aa3_wide.ssa" <<'SSA_EOF'
import re, sys
ssa = open(sys.argv[1]).read()
syms = set(re.findall(r"\$[A-Za-z0-9_.]+", ssa))
longest = max(len(x) for x in syms)
assert longest < 1024, f"symbol of {longest} bytes"
def fn(name):
    m = re.search(r"function [^\n]*\$pion_fn_" + name + r"\(.*?\n\}", ssa, re.S)
    assert m, name
    return m.group(0)
wide = fn("mk_wide")
w = re.findall(r"\$pion_alloc_uninit\(w (\d+), w 8196, l (\$pion_ops_slots_w_[0-9a-f]{32})\)", wide)
assert w and w[0][0] == str(8 * 4018), f"wide alloc {w}"
drop_name = w[0][1].replace("$pion_ops_slots_", "$pion_drop_slots_")
helper = re.search(r"function \$" + re.escape(drop_name[1:]) + r"\(l %p\) \{.*?\n\}", ssa, re.S).group(0)
assert helper.count("call $pion_rc_dec(") == 1 and "add %p, 32128\n" in helper, helper[:300]
# `(w 8, w tag_flags, l drop)` or the compact `$pion_box1(w tag | drop << 4 | retains << 9`.
def alloc8(body, tag_flags, drop):
    want = (tag_flags & 15) | ((drop if tag_flags & 4096 else 0) << 4)
    return f"(w 8, w {tag_flags}, l {drop})" in body or any(int(m) % 512 == want for m in re.findall(r"\$pion_box1\(w (\d+)", body))
assert alloc8(fn("keep"), 4100, 1), "shadowed None : String must keep DROP_MASK 1"
assert alloc8(fn("keep_opt"), 4100, 1), "shadowed None : Option[String] must keep DROP_MASK 1"
assert alloc8(fn("real_none"), 4, 0), "Option::None literal keeps the static-null fast path"
print("longest symbol", longest, "wide ops", w[0][1])
SSA_EOF
OUT_WIDE_DEV=$("$TMP_DIR/aa3_wide_dev")
echo "p89 aa3 wide dev -> $OUT_WIDE_DEV"
[ "$OUT_WIDE_DEV" = "$EXP_AA3_WIDE" ] || { echo "FAIL: aa3 wide dev mismatch (expected '$EXP_AA3_WIDE')" >&2; exit 1; }
OUT_WIDE_REL=$("$PIONC" run --release "$TMP_DIR/aa3_wide.pion")
echo "p89 aa3 wide release -> $OUT_WIDE_REL"
[ "$OUT_WIDE_REL" = "$EXP_AA3_WIDE" ] || { echo "FAIL: aa3 wide release mismatch" >&2; exit 1; }
PION_CACHE_DIR="$CAS_DIR/asan_wide" "$PIONC" build --release --emit-obj "$TMP_DIR/aa3_wide.o" "$TMP_DIR/aa3_wide.pion"
"$CC_BIN" -fsanitize=address "$TMP_DIR/aa3_wide.o" "$TMP_DIR/libpionrt_asan.a" -lm -lpthread -o "$TMP_DIR/aa3_wide_asan"
OUT_WIDE_ASAN=$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/aa3_wide_asan")
echo "p89 aa3 wide ASan -> $OUT_WIDE_ASAN"
[ "$OUT_WIDE_ASAN" = "$EXP_AA3_WIDE" ] || { echo "FAIL: aa3 wide ASan mismatch" >&2; exit 1; }

# =====================================================================
# Part 6 (pion#1920): two distinct wide (>127-slot) structs in separate
# slices of a grouped (>=17 files, >=8k-weight) package must get distinct
# content-addressed `$pion_ops_slots_w_<32hex>` descriptors and drop
# cleanly under dev and release (no double-as-pointer SIGSEGV).
# =====================================================================
WPKG="$TMP_DIR/w1920_pkg"
mkdir -p "$WPKG/wdep" "$WPKG/wapp"
cat > "$WPKG/wdep/pion.toml" <<'EOF'
[package]
name = "wdep"
version = "0.1.0"
EOF
cat > "$WPKG/wapp/pion.toml" <<'EOF'
[package]
name = "wapp"
version = "0.1.0"

[dependencies]
wdep = { path = "../wdep" }
EOF
python3 -S - "$WPKG/wdep" <<'GEN_EOF'
import os, sys

d = sys.argv[1]

def mk_struct(name, n, str_slots):
    ss = set(str_slots)
    lines = [f"pub struct {name} {{"]
    for i in range(n):
        ty = "String" if i in ss else "Double"
        lines.append(f"  f{i} : {ty}")
    lines.append("}")
    return "\n".join(lines) + "\n"

def mk_ctor(fn_name, name, n, str_slots, pad_lines):
    ss = set(str_slots)
    pad = "".join(f"  // pad {i}\n" for i in range(pad_lines))
    inits = []
    for i in range(n):
        if i in ss:
            inits.append(f'    f{i}: "{name}_{i}_" + k.to_string(),')
        else:
            inits.append(f"    f{i}: 0.282842712474619,")
    return (
        f"pub fn {fn_name}(k : Int) -> {name} {{\n"
        + pad
        + f"  {name}::{{\n"
        + "\n".join(inits)
        + "\n  }\n}\n"
    )

open(os.path.join(d, "types.pion"), "w").write(
    mk_struct("WideA", 149, [0, 3, 148]) + mk_struct("WideB", 138, [1, 4, 137])
)
open(os.path.join(d, "a.pion"), "w").write(
    mk_ctor("mk_wide_a", "WideA", 149, [0, 3, 148], 4200) + "pub fn a_end() -> Int { 0 }\n"
)
open(os.path.join(d, "b.pion"), "w").write(
    mk_ctor("mk_wide_b", "WideB", 138, [1, 4, 137], 4200) + "pub fn b_end() -> Int { 0 }\n"
)
open(os.path.join(d, "run.pion"), "w").write(
    """pub fn run_wide(k : Int) -> (Double, Double, Int) {
  let a = mk_wide_a(k)
  let b = mk_wide_b(k)
  (a.f1, b.f0, a.f0.length() + a.f3.length() + a.f148.length() + b.f1.length() + b.f4.length() + b.f137.length())
}
"""
)
for i in range(14):
    open(os.path.join(d, f"p{i}.pion"), "w").write(f"pub fn pad_{i}() -> Int {{ {i} }}\n")
GEN_EOF
cat > "$WPKG/wapp/main.pion" <<'EOF'
import "wdep"

pub fn main(world : World) -> Int {
  let mut total = 0
  let mut da = 0.0
  let mut db = 0.0
  for k in 0..<10 {
    let (xa, xb, n) = wdep::run_wide(k)
    da = xa
    db = xb
    total = total + n
  }
  io_println(world, "w1920 ok da=" + da.to_string() + " db=" + db.to_string() + " total=" + total.to_string())
  0
}
EOF
EXP_W1920="w1920 ok da=0.282842712474619 db=0.282842712474619 total=580"
PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS_DIR/w1920_dev" "$PIONC" build -o "$TMP_DIR/w1920_dev" "$WPKG/wapp" > "$TMP_DIR/w1920_dev_build.log" 2>&1
grep -Eq '\[cas\] slices=wdep__[^ ]+ made=([2-9]|[1-9][0-9]+)/' "$TMP_DIR/w1920_dev_build.log" || { cat "$TMP_DIR/w1920_dev_build.log" >&2; echo "FAIL: w1920 did not trigger multi-slice emit" >&2; exit 1; }
python3 -S - "$CAS_DIR/w1920_dev/ssa" <<'PACK_EOF'
import glob, re, sys
packs = glob.glob(sys.argv[1] + "/*.pack")
assert packs, "expected .pack file for sliced wdep"
ops = set()
for p in packs:
    text = open(p, "rb").read().decode("latin1")
    ops.update(re.findall(r"data (\$pion_ops_slots_w_[0-9a-f]{32}) =", text))
assert len(ops) >= 2, f"expected >=2 distinct wide ops descriptors in pack, got {sorted(ops)}"
print("w1920 pack wide ops:", sorted(ops))
PACK_EOF
OUT_W1920_DEV=$("$TMP_DIR/w1920_dev")
echo "p89 w1920 dev -> $OUT_W1920_DEV"
[ "$OUT_W1920_DEV" = "$EXP_W1920" ] || { echo "FAIL: w1920 dev mismatch (expected '$EXP_W1920')" >&2; exit 1; }
PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS_DIR/w1920_rel" "$PIONC" build --release -o "$TMP_DIR/w1920_rel" "$WPKG/wapp" > "$TMP_DIR/w1920_rel_build.log" 2>&1
grep -Eq '\[cas\] slices=wdep__[^ ]+ made=([2-9]|[1-9][0-9]+)/' "$TMP_DIR/w1920_rel_build.log" || { cat "$TMP_DIR/w1920_rel_build.log" >&2; echo "FAIL: w1920 release did not trigger multi-slice emit" >&2; exit 1; }
OUT_W1920_REL=$("$TMP_DIR/w1920_rel")
echo "p89 w1920 release -> $OUT_W1920_REL"
[ "$OUT_W1920_REL" = "$EXP_W1920" ] || { echo "FAIL: w1920 release mismatch (expected '$EXP_W1920')" >&2; exit 1; }

echo "p89_unit_enum: ALL PASSED"
