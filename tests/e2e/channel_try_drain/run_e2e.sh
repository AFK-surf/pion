#!/bin/sh
# `Channel::try_drain(dst, max) -> Result[Int, Unit]`: single-lock batch receive
# into an `Array[T]` for scalars, Strings, ImmArrays, pointer structs and flat
# `val struct` arrays (dev, --release, Wasm32 SSA + JS runtimes, ASan, TSan),
# exact alloc/RC balance under `--profile=alloc,rc`, a bounded channel whose
# blocked senders must all be woken by one drain, and the type checker's
# arity / argument diagnostics for every `Channel` method.
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
CAS_DIR="$TMP_DIR/cas"
mkdir -p "$CAS_DIR"
export PION_CACHE_DIR="$CAS_DIR/dev"

cat > "$TMP_DIR/st.pion" <<'EOF'
val struct Pt {
  id : Int
  tag : String
}

struct Rec {
  n : Int64
  name : String
}

fn res(r : Result[Int, Unit]) -> String {
  match r {
    Ok(n) => "ok" + n.to_string()
    Err(_) => "err"
  }
}

pub fn main(w : World) -> Int {
  let mut out = ""
  // Int: empty, max <= 0, max < count, wrap-around, closed with data, then Err.
  let ch : Channel[Int] = Channel::new(4)
  let xs : Array[Int] = [-1]
  out = out + res(ch.try_drain(xs, 8)) + " "
  let mut i = 0
  while i < 3 {
    let _ = ch.send(i)
    i = i + 1
  }
  out = out + res(ch.try_drain(xs, 2)) + " "
  while i < 6 {
    let _ = ch.send(i)
    i = i + 1
  }
  out = out + res(ch.try_drain(xs, 0)) + res(ch.try_drain(xs, -3)) + " "
  ch.close()
  out = out + res(ch.try_drain(xs, 100)) + " " + res(ch.try_drain(xs, 100)) + res(ch.try_drain(xs, 0)) + " ["
  for x in xs {
    out = out + x.to_string() + ","
  }
  out = out + "] "
  // Int64 / Double / Bool on an unbounded channel that grows past its initial ring.
  let c64 : Channel[Int64] = Channel::new(0)
  let cd : Channel[Double] = Channel::new(0)
  let cb : Channel[Bool] = Channel::new(0)
  let mut j = 0
  while j < 40 {
    let _ = c64.send(j.to_int64() * 1000000000L)
    let _ = cd.send(j.to_double() / 4.0)
    let _ = cb.send(j % 3 == 0)
    j = j + 1
  }
  let ls : Array[Int64] = []
  let ds : Array[Double] = []
  let bs : Array[Bool] = [false]
  let _ = c64.try_drain(ls, 25)
  let _ = c64.try_drain(ls, 25)
  let _ = cd.try_drain(ds, 1000)
  let _ = cb.try_drain(bs, 1000)
  let mut nb = 0
  for b in bs {
    if b {
      nb = nb + 1
    }
  }
  out = out + ls.length().to_string() + ":" + ls[39].to_string() + " " + ds.length().to_string() + ":" +
    ds[39].to_string() + " " + bs.length().to_string() + ":" + nb.to_string() + " "
  // RC payloads: String, ImmArray[String], pointer struct, flat val struct.
  let cs : Channel[String] = Channel::new(3)
  let ci : Channel[ImmArray[String]] = Channel::new(0)
  let cr : Channel[Rec] = Channel::new(0)
  let cp : Channel[Pt] = Channel::new(2)
  let ss : Array[String] = ["pre"]
  let ims : Array[ImmArray[String]] = []
  let rs : Array[Rec] = []
  let ps : Array[Pt] = [Pt::{ id: -1, tag: "p" + (-1).to_string() }]
  let mut k = 0
  while k < 5 {
    let _ = cs.send("s" + k.to_string())
    let _ = ci.send(["a" + k.to_string(), "b" + k.to_string()])
    let _ = cr.send(Rec::{ n: k.to_int64(), name: "r" + k.to_string() })
    let _ = cp.send(Pt::{ id: k, tag: "t" + k.to_string() })
    if k % 2 == 1 {
      let _ = cs.try_drain(ss, 1)
      let _ = cp.try_drain(ps, 2)
    }
    k = k + 1
  }
  cs.close()
  cp.close()
  out = out + res(cs.try_drain(ss, 64)) + res(cs.try_drain(ss, 64)) + res(cp.try_drain(ps, 64)) +
    res(cp.try_drain(ps, 64)) + res(ci.try_drain(ims, 64)) + res(cr.try_drain(rs, 3)) + res(cr.try_drain(rs, 3)) + " "
  for s in ss {
    out = out + s
  }
  out = out + " "
  for p in ps {
    out = out + p.id.to_string() + p.tag
  }
  out = out + " " + ims[4][1] + ims[0][0] + " " + rs[4].name + rs[4].n.to_string() + rs.length().to_string()
  io_println(w, out)
  0
}
EOF
EXPECT_ST="ok0 ok2 ok0ok0 ok4 errok0 [-1,0,1,2,3,4,5,] 40:39000000000 40:9.75 41:14 ok3errok1errok5ok3ok2 pres0s1s2s3s4 -1p-10t01t12t23t34t4 b4a0 r445"

cat > "$TMP_DIR/mt.pion" <<'EOF'
pub fn main(w : World) -> Int {
  let senders = 6
  let per = 3000
  // Capacity 2: most senders are blocked in `send` whenever the consumer drains,
  // so one drain must wake all of them (a single signal would strand the rest).
  let ch : Channel[String] = Channel::new(2)
  let done = AtomicInt::new(0)
  let got : Array[String] = []
  scope(w, fn(s : Scope) -> Unit {
    let mut k = 0
    while k < senders {
      let id = k
      spawn(s, fn() -> Unit {
        let mut i = 0
        while i < per {
          let msg = (id * per + i).to_string()
          // Wasm runs spawn synchronously, so fall back to send under pressure.
          if id == 0 && ch.try_send(msg) == Ok(true) {
            i = i + 1
            continue
          }
          let _ = ch.send(msg)
          i = i + 1
        }
        if done.fetch_add(1) == senders - 1 {
          ch.close()
        }
      })
      k = k + 1
    }
    while true {
      match ch.recv() {
        Some(v) => got.push(v)
        None => break
      }
      while true {
        match ch.try_drain(got, 64) {
          Ok(n) => if n == 0 { break }
          Err(_) => break
        }
      }
    }
  })
  let mut sum = 0
  for v in got {
    sum = sum + v.to_int().unwrap_or(0)
  }
  io_println(w, "MT n=" + got.length().to_string() + " sum=" + sum.to_string())
  0
}
EOF
EXPECT_MT="MT n=18000 sum=161991000"

# Unannotated `Channel::new` / `Mutex::new([])` receivers: `recv()` / `try_recv()` /
# `recv_timeout()` results compared with `None` (either side), next to a boxed
# `Option[_]` comparison in the same unit.
cat > "$TMP_DIR/uo.pion" <<'EOF'
fn ob(b : Bool) -> String {
  if b { "T" } else { "F" }
}

fn seven() -> Int {
  7
}

trait Scorer {
  score(self : Self) -> Int
}

struct Player {
  points : Int
}

impl Scorer for Player {
  fn score(self : Player) -> Int { self.points + 1 }
}

fn partial(cond : Bool) -> Bool {
  let marks : Array[Int] = []
  let bump = fn() -> Unit { marks.push(1) }
  let x : Option[Int] = (if cond { bump(); Some(None) } else { None }).unwrap_or(None)
  let t = (if cond { bump(); Some((1, None)) } else { None }).unwrap_or((2, Some(3)))
  let y = (if cond { bump(); Ok(None) } else { Err(()) }).unwrap_or(Some(3))
  if cond {
    marks.length() == 3 && x == None && t.0 == 1 && t.1 == None && y == None
  } else {
    marks.length() == 0 && x == None && t.0 == 2 && t.1 == Some(3) && y == Some(3)
  }
}

pub fn main(w : World) -> Int {
  let mut out = ""
  // Unannotated receivers: the checker leaves `Channel[_]`, lowering defaults it.
  let first = Channel::new(2)
  first.close()
  out = out + ob(first.recv() == None) + ob(None == first.recv())
  out = out + ob(first.try_recv() == Ok(None)) + ob(first.recv_timeout(0L) == Ok(None)) + " "
  let second = Channel::new(1)
  let _ = second.send(7)
  // Open and empty: `Err(())`, not `Ok(None)`.
  out = out + ob(second.recv() == Some(7)) + ob(second.try_recv() == Ok(None)) + " "
  let m = Mutex::new([])
  m.set([])
  m.update(fn(v : Array[Int]) { v.push(3); v })
  out = out + m.with_lock(fn(v : Array[Int]) { v.length() }).to_string() + " "
  // The boxed `Option[_]` eq of `None == None` in the same unit as the packed ones.
  out = out + ob((None as Option[String]) == None) + ob(seven() == 7)
  let ch = Channel::new(2)
  let _ = ch.try_send(1)
  out = out + " " + ch.recv().unwrap_or(0).to_string()
  out = out + ch.try_recv().unwrap_or(None).unwrap_or(9).to_string()
  let _ = ch.try_send(2)
  ch.close()
  let value = match ch.recv() { Some(v) => v.to_string(); None => "N" }
  out = out + value + ch.try_recv().unwrap_or(Some(3)).unwrap_or(4).to_string()
  out = out + None.unwrap_or(0).to_string()
  out = out + Err("e").unwrap_or("ok").length().to_string()
  let xs : Array[Int] = None.unwrap_or([])
  out = out + xs.length().to_string()
  out = out + " " + ob(partial(true)) + ob(partial(false))
  let player = Player::{ points: 41 }
  let scorer : dyn Scorer = None.unwrap_or(move player)
  out = out + scorer.score().to_string()
  let empty : Option[dyn Scorer] = None
  let other = Player::{ points: 6 }
  out = out + empty.unwrap_or(move other).score().to_string()
  io_println(w, out)
  0
}
EOF
EXPECT_UO="TTTT TF 1 TT 1924020 TT427"

# No explicit send: Wasm must include the transitive send implementation.
cat > "$TMP_DIR/offer.pion" <<'EOF'
trait Scorer {
  score(self : Self) -> Int
}

struct Player {
  points : Int
}

impl Scorer for Player {
  fn score(self : Player) -> Int {
    self.points + 1
  }
}

struct Offer[T] {
  label : String
}

fn offer_fresh[T](v : Offer[T]) -> Result[Bool, Unit] {
  let ch : Channel[Offer[T]] = Channel::new(1)
  ch.try_send(v)
}

fn status(r : Result[Bool, Unit]) -> String {
  match r {
    Ok(sent) => if sent { "Y" } else { "C" }
    Err(_) => "F"
  }
}

pub fn main(w : World) -> Int {
  let ch : Channel[Int] = Channel::new(2)
  let mut out = status(ch.try_send(1))
  out = out + status(ch.try_send(2)) + status(ch.try_send(3))
  out = out + ch.recv().unwrap_or(0).to_string() + status(ch.try_send(4))
  ch.close()
  out = out + status(ch.try_send(5))
  out = out + ch.recv().unwrap_or(0).to_string() + ch.recv().unwrap_or(0).to_string()
  let q : Channel[Int] = Channel::new(-1)
  let mut i = 0
  while i < 64 {
    if status(q.try_send(i)) != "Y" { return 1 }
    i = i + 1
  }
  q.close()
  out = out + status(q.try_send(0))
  let u = Channel::new(1)
  out = out + status(u.try_send(7)) + status(u.try_send(8))
  if !(u.recv() == Some(7)) { return 3 }
  let arrays : Channel[Array[Int]] = Channel::new(1)
  let a : Array[Int] = [7]
  out = out + status(arrays.try_send(move a))
  let b : Array[Int] = [8]
  out = out + status(arrays.try_send(move b))
  arrays.close()
  let c : Array[Int] = [9]
  out = out + status(arrays.try_send(move c))
  match arrays.recv() {
    Some(xs) => out = out + xs[0].to_string()
    None => return 2
  }
  let scores : Channel[dyn Scorer] = Channel::new(1)
  let player = Player::{ points: 41 }
  if scores.try_send(move player) != Ok(true) { return 4 }
  match scores.recv() {
    Some(s) => if s.score() != 42 { return 5 }
    None => return 6
  }
  let empty : Channel[Array[Int]] = Channel::new(1)
  let fresh : Array[Int] = []
  if empty.try_send(move fresh) != Ok(true) { return 7 }
  match empty.recv() {
    Some(xs) => {
      xs.push(23)
      if xs.length() != 1 || xs[0] != 23 { return 8 }
    }
    None => return 9
  }
  let imm : Channel[ImmArray[Int]] = Channel::new(1)
  if imm.try_send(ImmArray::new()) != Ok(true) { return 12 }
  match imm.recv() {
    Some(xs) => if xs.length() != 0 { return 13 }
    None => return 14
  }
  let opts : Channel[Option[Int]] = Channel::new(1)
  if opts.try_send(None) != Ok(true) { return 15 }
  if opts.recv() != Some(None) { return 16 }
  let player_offer : Offer[Player] = Offer::{ label: "player" }
  let text_offer : Offer[String] = Offer::{ label: "generic" }
  if offer_fresh(player_offer) != Ok(true) { return 10 }
  if offer_fresh(text_offer) != Ok(true) { return 11 }
  io_println(w, out)
  0
}
EOF
EXPECT_OFFER="YYF1YC24CYFYFC7"

check_out() {
  if [ "$3" != "$2" ]; then
    echo "FAIL: channel_try_drain $1 output mismatch:" >&2
    echo "  got:    $3" >&2
    echo "  expect: $2" >&2
    exit 1
  fi
  echo "channel_try_drain $1 -> ok"
}

for P in st mt uo offer; do
  case "$P" in offer) EXPECT="$EXPECT_OFFER" ;; st) EXPECT="$EXPECT_ST" ;; mt) EXPECT="$EXPECT_MT" ;; *) EXPECT="$EXPECT_UO" ;; esac
  check_out "$P dev" "$EXPECT" "$("$PIONC" run "$TMP_DIR/$P.pion")"
  PION_CACHE_DIR="$CAS_DIR/rel" "$PIONC" build --release -o "$TMP_DIR/${P}_rel" "$TMP_DIR/$P.pion"
  check_out "$P release" "$EXPECT" "$("$TMP_DIR/${P}_rel")"
  if command -v node >/dev/null 2>&1; then
    # In-module SSA template (no host import) ...
    PION_CACHE_DIR="$CAS_DIR/wasm" "$PIONC" build --target wasm32 -o "$TMP_DIR/$P.wasm" "$TMP_DIR/$P.pion"
    if grep -q pion_chan_try_drain "$TMP_DIR/$P.wasm"; then
      echo "FAIL: $P.wasm imports pion_chan_try_drain instead of materializing it" >&2
      exit 1
    fi
    if [ "$P" = offer ]; then
      node - "$TMP_DIR/$P.wasm" <<'JS'
const mod = new WebAssembly.Module(require("fs").readFileSync(process.argv[2]));
for (const imp of WebAssembly.Module.imports(mod)) {
  if (/^pion_chan_/.test(imp.name)) throw Error("unexpected channel import: " + imp.name);
}
JS
    fi
    check_out "$P wasm32" "$EXPECT" "$(PION_CACHE_DIR="$CAS_DIR/wasm" "$PIONC" run --target wasm32 "$TMP_DIR/$P.pion")"
  else
    echo "NOTE: node unavailable; skipping wasm32 run"
  fi
done

# Exact alloc/RC balance: every value moved into `dst` (and every dropped
# flat-struct box) is accounted for, natively and in the JS Wasm runtime.
PROF_LIB="${PION_RT_PROF_LIB:-$ROOT_DIR/out/libpionrt_prof.a}"
check_inuse() {
  python3 -S - "$2" "$1" << 'PY'
import json, sys
m = json.load(open(sys.argv[1]))["managed"]
if m["inuse_count"] != 0 or m["inuse_bytes"] != 0 or m["alloc_count"] != m["free_count"]:
    sys.exit("FAIL: channel_try_drain %s leaks: %s" % (sys.argv[2], m))
print("channel_try_drain %s alloc/rc balanced: %d allocs, inuse=0" % (sys.argv[2], m["alloc_count"]))
PY
}
if [ -s "$PROF_LIB" ]; then
  for P in st uo offer; do
    case "$P" in st) EXPECT="$EXPECT_ST" ;; uo) EXPECT="$EXPECT_UO" ;; *) EXPECT="$EXPECT_OFFER" ;; esac
    env -u PION_RT_LIB PION_RT_PROF_LIB="$PROF_LIB" PION_CACHE_DIR="$CAS_DIR/prof" \
      "$PIONC" run --profile=alloc,rc --profile-out "$TMP_DIR/$P.prof.json" "$TMP_DIR/$P.pion" > "$TMP_DIR/profile.out"
    check_out "$P native profile" "$EXPECT" "$(head -n 1 "$TMP_DIR/profile.out")"
    check_inuse "$P native" "$TMP_DIR/$P.prof.json"
    if command -v node >/dev/null 2>&1; then
      env -u PION_RT_LIB PION_RT_PROF_LIB="$PROF_LIB" PION_CACHE_DIR="$CAS_DIR/profw" \
        "$PIONC" run --target wasm32 --profile=alloc,rc --profile-out "$TMP_DIR/${P}w.prof.json" "$TMP_DIR/$P.pion" > "$TMP_DIR/profile.out"
      check_out "$P wasm32-js profile" "$EXPECT" "$(head -n 1 "$TMP_DIR/profile.out")"
      check_inuse "$P wasm32-js" "$TMP_DIR/${P}w.prof.json"
    fi
  done
else
  echo "NOTE: no libpionrt_prof.a; skipping --profile=alloc,rc balance"
fi

CC_BIN="${CC:-cc}"
for KIND in address thread; do
  if CC="$CC_BIN" sh "$ROOT_DIR/scripts/san-rt.sh" "$KIND" "$TMP_DIR/libpionrt_$KIND.a"; then
    printf '#!/bin/sh\nexec "%s" -fsanitize=%s "$@"\n' "$CC_BIN" "$KIND" > "$TMP_DIR/cc_$KIND.sh"
    chmod +x "$TMP_DIR/cc_$KIND.sh"
    for P in st mt uo offer; do
      case "$P" in offer) EXPECT="$EXPECT_OFFER" ;; st) EXPECT="$EXPECT_ST" ;; uo) EXPECT="$EXPECT_UO" ;; *) EXPECT="$EXPECT_MT" ;; esac
      CC="$TMP_DIR/cc_$KIND.sh" PION_RT_LIB="$TMP_DIR/libpionrt_$KIND.a" PION_CACHE_DIR="$CAS_DIR/$KIND" \
        "$PIONC" build --release -o "$TMP_DIR/${P}_$KIND" "$TMP_DIR/$P.pion"
      check_out "$P $KIND" "$EXPECT" "$("$TMP_DIR/${P}_$KIND")"
    done
  else
    echo "NOTE: cc -fsanitize=$KIND unavailable; skipping"
  fi
done

# Type checker: arity and argument types of try_drain, plus arity of the other methods.
cat > "$TMP_DIR/bad.pion" <<'EOF'
pub fn f(ch : Channel[Int], xs : Array[Int], ss : Array[String]) -> Unit {
  let _ = ch.try_drain(xs)
  let _ = ch.try_drain(ss, 4)
  let _ = ch.try_drain(xs, 4L)
  let _ = ch.send()
  let _ = ch.send(1, 2)
  let _ = ch.recv(1)
  ch.close(xs)
  let _ = ch.try_send()
  let _ = ch.try_send("bad")
  let arrays : Channel[Array[Int]] = Channel::new(1)
  let _ = arrays.try_send(xs)
  let _ = arrays.try_send([])
}
EOF
RC=0
OUT="$("$PIONC" check --json "$TMP_DIR/bad.pion" 2>&1)" || RC=$?
[ "$RC" -ne 0 ] || { echo "FAIL: bad.pion type-checked: $OUT" >&2; exit 1; }
for want in '"line":2,"col":[0-9]*,"code":"E_ARITY_MISMATCH"' \
  '"line":3,"col":24,"code":"E_TYPE_MISMATCH"' \
  '"line":4,"col":28,"code":"E_TYPE_MISMATCH"' \
  '"line":5,"col":[0-9]*,"code":"E_ARITY_MISMATCH"' \
  '"line":6,"col":[0-9]*,"code":"E_ARITY_MISMATCH"' \
  '"line":7,"col":13,"code":"E_ARITY_MISMATCH"' \
  '"line":8,"col":5,"code":"E_ARITY_MISMATCH"' \
  '"line":9,"col":[0-9]*,"code":"E_ARITY_MISMATCH"' \
  '"line":10,"col":[0-9]*,"code":"E_TYPE_MISMATCH"' \
  '"line":12,"col":[0-9]*,"code":"E_NOT_SEND"' \
  '"line":13,"col":[0-9]*,"code":"E_NOT_SEND"'; do
  printf '%s' "$OUT" | grep -Eq "$want" || { echo "FAIL: missing diagnostic /$want/: $OUT" >&2; exit 1; }
done

echo "[PASS] channel_try_drain (dev + release + wasm32 SSA/JS + alloc/rc balance + ASan + TSan + diagnostics)"
