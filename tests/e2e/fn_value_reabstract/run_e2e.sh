#!/bin/sh
# A closure whose return type keeps an untyped `Ok`/`Err` leaf (open `Option` returns
# are rejected at check time and annotated here), used as a value where a refined
# function type is expected (function parameter, struct field, annotated `let`, erased
# generic parameter, `Array[Fn]`, returned / merged closure, 4-parameter callback
# capturing a String, `Option[Int]` / `Option[Struct]` / `Result[Option[String], Int]`
# returns), is called across native dev / --release / ASan+LSan / TSan and Wasm32.
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
CAS_DIR="$TMP_DIR/cas"
mkdir -p "$CAS_DIR"

cat > "$TMP_DIR/rb.pion" <<'EOF'
struct P {
  x : Int
}

struct Hold {
  f : () -> (Option[String], Option[Int])
}

fn so(o : Option[String]) -> String {
  match o {
    Some(s) => "S(" + s + ")"
    None => "N"
  }
}

fn io(o : Option[Int]) -> String {
  match o {
    Some(v) => "S(" + v.to_string() + ")"
    None => "N"
  }
}

fn po(o : Option[P]) -> String {
  match o {
    Some(p) => "S(" + p.x.to_string() + ")"
    None => "N"
  }
}

fn run(f : () -> (Option[String], Option[Int])) -> String {
  let (a, b) = f()
  so(a) + io(b)
}

fn run_s(f : (Int, Double, String, P) -> Option[String], q : P) -> String {
  so(f(1, 2.5, "k", q))
}

fn run_i(f : (Int) -> Option[Int]) -> String {
  io(f(3))
}

fn run_p(f : (String) -> Option[P]) -> String {
  po(f("z"))
}

fn run_r(f : (Int) -> Result[Option[String], Int]) -> String {
  match f(0) {
    Ok(o) => "O" + so(o)
    Err(e) => "E" + e.to_string()
  }
}

fn apply[T](f : () -> T) -> T {
  f()
}

fn app[X, Y](x : X, f : (X) -> Y) -> Y {
  f(x)
}

fn run_e(f : () -> Result[Int, Int]) -> String {
  match f() {
    Ok(v) => "O" + v.to_string()
    Err(e) => "E" + e.to_string()
  }
}

// `--release` inlines `app`, which binds each closure to a local of the refined type.
fn inlined(k : Int) -> String {
  app(fn() { (None, Some(k)) }, fn(f : () -> (Option[String], Option[Int])) { run(f) }) + "," +
  app(fn() { Err(k) }, fn(f : () -> Result[Int, Int]) { run_e(f) })
}

fn pick(c : Bool, f : () -> (Option[String], Option[Int])) -> () -> (Option[String], Option[Int]) {
  if c { f } else { fn() { (Some("x"), Some(9)) } }
}

pub fn main(world : World) -> Int {
  let z : Option[Int] = None
  let kept : Option[String] = None
  let tag = "t" + z.is_none().to_string()
  let inner = fn() -> (Option[String], Option[Int]) {
    match z {
      Some(_) => (None, Some(1))
      None => (None, None)
    }
  }
  let mut out = ""
  // function parameter
  out = out + run(inner)
  // struct field
  let h = Hold::{ f: inner }
  let (b1, b2) = (h.f)()
  out = out + "," + so(b1) + io(b2)
  // annotated let
  let g : () -> (Option[String], Option[Int]) = inner
  let (c1, c2) = g()
  out = out + "," + so(c1) + io(c2)
  // generic apply refined by an if merge
  let (d1, d2) = if kept.is_some() { (kept, None) } else { apply(inner) }
  out = out + "," + so(d1) + io(d2)
  // Array[Fn]
  let fs : Array[() -> (Option[String], Option[Int])] = [inner]
  fs.push(inner)
  let (e1, e2) = fs[1]()
  out = out + "," + so(e1) + io(e2)
  // returned through a function / if merge
  let (f1, f2) = pick(true, inner)()
  out = out + "," + so(f1) + io(f2)
  // multi-parameter callbacks, capturing an RC string
  let s4 = fn(a : Int, d : Double, s : String, q : P) -> Option[String] {
    match z {
      Some(_) => None
      None => if tag.length() + s.length() + a + q.x > 1000 || d > 1000.0 { None } else { None }
    }
  }
  out = out + "," + run_s(s4, P::{ x: 7 })
  let i1 = fn(a : Int) -> Option[Int] {
    match z {
      Some(_) => None
      None => if a > 0 { None } else { None }
    }
  }
  out = out + "," + run_i(i1)
  let p1 = fn(s : String) -> Option[P] {
    match z {
      Some(_) => None
      None => if s.length() > 0 { None } else { None }
    }
  }
  out = out + "," + run_p(p1)
  let r1 = fn(a : Int) -> Result[Option[String], Int] {
    match z {
      Some(_) => Err(a)
      None => Ok(None)
    }
  }
  out = out + "," + run_r(r1)
  // match merge of closures
  let m = match kept {
    Some(_) => fn() { (kept, Some(2)) }
    None => inner
  }
  let (g1, g2) = m()
  out = out + "," + so(g1) + io(g2)
  // bound by an inlined generic call
  out = out + "," + inlined(tag.length())
  // many conversions in a loop (RC churn)
  let mut k = 0
  let mut acc = 0
  while k < 2000 {
    let hk = Hold::{ f: inner }
    let (x1, _) = (hk.f)()
    if x1.is_none() { acc = acc + 1 }
    k = k + 1
  }
  out = out + "," + acc.to_string()
  io_println(world, "RB " + out)
  0
}
EOF
EXPECT="RB NN,NN,NN,NN,NN,NN,N,N,N,ON,NN,NS(5),E5,2000"
check_out() {
  [ "$2" = "$EXPECT" ] || { echo "FAIL: fn_value_reabstract $1: $2 (want $EXPECT)" >&2; exit 1; }
  echo "fn_value_reabstract $1 -> $2"
}

check_out dev "$(PION_CACHE_DIR="$CAS_DIR/dev" "$PIONC" run "$TMP_DIR/rb.pion")"
PION_CACHE_DIR="$CAS_DIR/rel" "$PIONC" build --release -o "$TMP_DIR/rb_rel" "$TMP_DIR/rb.pion"
check_out release "$("$TMP_DIR/rb_rel")"
if command -v node >/dev/null 2>&1; then
  check_out wasm32 "$(PION_CACHE_DIR="$CAS_DIR/wasm" "$PIONC" run --target wasm32 "$TMP_DIR/rb.pion")"
else
  echo "NOTE: node unavailable; skipping wasm32 run"
fi

CC_BIN="${CC:-cc}"
if [ "$(uname -s)" = "Darwin" ]; then
  ASAN_OPTS="detect_leaks=0:halt_on_error=1"
else
  ASAN_OPTS="detect_leaks=1:halt_on_error=1"
fi
for KIND in address thread; do
  if CC="$CC_BIN" sh "$ROOT_DIR/scripts/san-rt.sh" "$KIND" "$TMP_DIR/libpionrt_$KIND.a" >/dev/null 2>&1; then
    printf '#!/bin/sh\nexec "%s" -fsanitize=%s "$@"\n' "$CC_BIN" "$KIND" > "$TMP_DIR/cc_$KIND.sh"
    chmod +x "$TMP_DIR/cc_$KIND.sh"
    for MODE in dev release; do
      FLAG=""
      [ "$MODE" = release ] && FLAG="--release"
      CC="$TMP_DIR/cc_$KIND.sh" PION_RT_LIB="$TMP_DIR/libpionrt_$KIND.a" PION_CACHE_DIR="$CAS_DIR/${KIND}_$MODE" \
        "$PIONC" build $FLAG -o "$TMP_DIR/rb_${KIND}_$MODE" "$TMP_DIR/rb.pion"
      RC=0
      if [ "$KIND" = address ]; then
        OUT="$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/rb_${KIND}_$MODE" 2>"$TMP_DIR/san.log")" || RC=$?
      else
        OUT="$("$TMP_DIR/rb_${KIND}_$MODE" 2>"$TMP_DIR/san.log")" || RC=$?
      fi
      [ "$RC" -eq 0 ] || { cat "$TMP_DIR/san.log" >&2; echo "FAIL: fn_value_reabstract $KIND $MODE exit $RC" >&2; exit 1; }
      check_out "$KIND $MODE" "$OUT"
    done
  else
    echo "NOTE: cc -fsanitize=$KIND unavailable; skipping"
  fi
done

echo "[PASS] fn_value_reabstract (dev + release + wasm32 + ASan/LSan + TSan)"
