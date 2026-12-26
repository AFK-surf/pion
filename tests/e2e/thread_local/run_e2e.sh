#!/bin/sh
# `#thread_local let` (SPEC.md §3.2): per-thread lazy bindings.
# 1. Native MT: 8 `spawn` workers each mutate their own effect-style box and
#    graph state (dev + --release), zero frozen/immortal objects and only
#    scope bookkeeping atomics under --profile=rc, every worker object dropped
#    at thread exit (managed in-use 0).
# 2. Workspace: `pub #thread_local` across packages, `pub use` re-export, a
#    private binding read by an upstream generic, cold / warm / strict stubs.
# 3. Every value kind (Int / Int64 / Float / Double / Bool / Unit / Char, heap
#    struct / Array / Map, Strong / Weak, niche Option[String], packed and boxed
#    `val struct`) on native dev, --release and Wasm32 (identical output, no new
#    Wasm imports), plus a multi-file package.
# 4. Recursive initialization panics (native + Wasm32).
# 4b. Borrowed reads / reuse of a dominating read keep ownership transfers sound.
# 5. ASan (+LSan) and TSan runs of the MT and borrowed-read programs.
set -eu
. "$(dirname -- "$0")/../lib.sh"

PIONC="${1:?usage: run_e2e.sh <pionc>}"
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
CASES="$ROOT_DIR/tests/e2e/thread_local/cases"
TMP_DIR=$(mktemp -d)
FIX_DIR="$TMP_DIR"
trap 'rm -rf "$FIX_DIR"' EXIT
HAS_NODE=0
if command -v node >/dev/null 2>&1; then HAS_NODE=1; fi
CC_BIN="${CC:-cc}"
# LeakSanitizer only exists on Linux (Apple Clang ASan rejects detect_leaks=1).
LSAN=0
if [ "$(uname -s)" = Linux ]; then LSAN=1; fi
PROF_LIB="${PION_RT_PROF_LIB:-$ROOT_DIR/out/libpionrt_prof.a}"

# Each program runs on its own (`OUT="$(...)" || fail_rc`) so a non-zero exit
# (e.g. a sanitizer report after correct stdout) fails the test; `$(...)` as a
# `check_out` argument would only see `check_out`'s own status.
fail_rc() {
  printf 'FAIL: thread_local %s exited with %s\n--- stdout\n%s\n' "$1" "$2" "$OUT" >&2
  exit 1
}

check_out() {
  if [ "$3" != "$2" ]; then
    printf 'FAIL: thread_local %s\n--- want\n%s\n--- got\n%s\n' "$1" "$2" "$3" >&2
    exit 1
  fi
}

# ---------------------------------------------------------------- 1. MT (fixture shared read-only with section 5)
wf > "$FIX_DIR/mt.pion" <<'EOF'
struct GraphState {
  mut nodes : Array[Int]
  mut names : Map[String, Int]
  mut epoch : Int
}

struct EffectBox {
  mut current : Option[String]
  mut depth : Int
}

#thread_local
let GRAPH : GraphState = GraphState::{ nodes: [], names: Map([]), epoch: 0 }

#thread_local
let CURRENT_BOX : EffectBox = EffectBox::{ current: None, depth: 0 }

fn with_effect(name : String, depth : Int) -> Int {
  let saved = CURRENT_BOX.current
  CURRENT_BOX.current = Some(name)
  CURRENT_BOX.depth = CURRENT_BOX.depth + 1
  let r = if depth > 0 { with_effect(name + ".", depth - 1) } else { CURRENT_BOX.depth }
  CURRENT_BOX.current = saved
  r
}

fn work(tid : Int) -> Int {
  let mut i = 0
  while i < 2000 {
    GRAPH.nodes.push(i + tid)
    GRAPH.epoch = GRAPH.epoch + 1
    i = i + 1
  }
  GRAPH.names.set("t" + tid.to_string(), tid)
  let deep = with_effect("t" + tid.to_string(), 3)
  let mut sum = 0
  let mut j = 0
  while j < GRAPH.nodes.length() {
    sum = sum + GRAPH.nodes[j]
    j = j + 1
  }
  let clean = match CURRENT_BOX.current {
    Some(_) => false
    None => true
  }
  if GRAPH.epoch == 2000 && GRAPH.names.length() == 1 && deep == 4 && clean { sum } else { -1 }
}

pub fn main(world : World) -> Int {
  let total = AtomicInt::new(0)
  let bad = AtomicInt::new(0)
  scope(world, fn(s : Scope) -> Unit {
    let mut t = 0
    while t < 8 {
      let tid = t
      spawn(s, fn() -> Unit {
        let r = work(tid)
        if r < 0 { let _ = bad.fetch_add(1) } else { let _ = total.fetch_add(r) }
      })
      t = t + 1
    }
  })
  io_println(world, "total=" + total.load().to_string() + " bad=" + bad.load().to_string())
  0
}
EOF
EXPECT_MT="total=16048000 bad=0"

# Pre-copy / build sanitizer runtimes once before e2e_pair (also honors PION_RT_ASAN_LIB / PION_RT_TSAN_LIB).
HAVE_TL_ASAN=0
HAVE_TL_TSAN=0
for KIND in address thread; do
  _pre=""
  if [ "$KIND" = address ]; then _pre="${PION_ASAN_RT_LIB:-${PION_RT_ASAN_LIB:-}}"; else _pre="${PION_TSAN_RT_LIB:-${PION_RT_TSAN_LIB:-}}"; fi
  _san_ok=0
  if [ -n "$_pre" ] && [ -s "$_pre" ] && { [ ! -f "$_pre.cc" ] || [ "$(cat "$_pre.cc")" = "$CC_BIN" ]; }; then
    cp "$_pre" "$FIX_DIR/libpionrt_$KIND.a"
    _san_ok=1
  elif CC="$CC_BIN" sh "$ROOT_DIR/scripts/san-rt.sh" "$KIND" "$FIX_DIR/libpionrt_$KIND.a"; then
    _san_ok=1
  fi
  if [ "$_san_ok" = "1" ]; then
    printf '#!/bin/sh\nexec "%s" -fsanitize=%s "$@"\n' "$CC_BIN" "$KIND" > "$FIX_DIR/cc_$KIND.sh"
    chmod +x "$FIX_DIR/cc_$KIND.sh"
    if [ "$KIND" = address ]; then HAVE_TL_ASAN=1; else HAVE_TL_TSAN=1; fi
  else
    echo "NOTE: cc -fsanitize=$KIND unavailable; skipping"
  fi
done

tl_group_a() {
  TMP_DIR="$TMP_DIR/tl_a"
  CAS_DIR="$TMP_DIR/cas"
  mkdir -p "$CAS_DIR/dev" "$CAS_DIR/rel" "$CAS_DIR/prof" "$CAS_DIR/ws" "$CAS_DIR/ws_strict" \
    "$CAS_DIR/wasm" "$CAS_DIR/mf" "$CAS_DIR/clmf" "$CAS_DIR/clmfw" "$CAS_DIR/address" "$CAS_DIR/thread"
  export PION_CACHE_DIR="$CAS_DIR/dev"

OUT="$("$PIONC" run "$FIX_DIR/mt.pion")" || fail_rc "mt dev" $?
check_out "mt dev" "$EXPECT_MT" "$OUT"
OUT="$(PION_CACHE_DIR="$CAS_DIR/rel" "$PIONC" run --release "$FIX_DIR/mt.pion")" || fail_rc "mt release" $?
check_out "mt release" "$EXPECT_MT" "$OUT"

if [ -s "$PROF_LIB" ]; then
  env -u PION_RT_LIB PION_RT_PROF_LIB="$PROF_LIB" PION_CACHE_DIR="$CAS_DIR/prof" \
    "$PIONC" run --profile=alloc,rc --profile-out "$TMP_DIR/mt.prof.json" "$FIX_DIR/mt.pion" > /dev/null
  python3 -S - "$TMP_DIR/mt.prof.json" << 'PY'
import json, sys
d = json.load(open(sys.argv[1]))
rc, m = d["rc"], d["managed"]
# No #thread_local object is ever frozen or immortalized: only the scope,
# closure and AtomicInt bookkeeping use shared (atomic) RC.
if rc["immortal"] != 0 or rc["atomic_inc"] + rc["atomic_dec"] > 200:
    sys.exit("FAIL: thread_local MT shared RC traffic: %s" % rc)
# Reads borrow the slot's value: the ~16k `GRAPH` / `CURRENT_BOX` reads cost no
# RC at all (only ownership transfers such as `saved` and the workers' strings).
if rc["inc"] + rc["dec"] > 400:
    sys.exit("FAIL: thread_local reads retain/release: %s" % rc)
# Every worker's GraphState / EffectBox (and their arrays, maps, strings) is
# released when its thread exits.
if m["inuse_count"] != 0 or m["alloc_count"] != m["free_count"]:
    sys.exit("FAIL: thread_local MT leaks at thread exit: %s" % m)
print("thread_local mt rc: immortal=0 atomic=%d owner_inc=%d owner_dec=%d, %d allocs, inuse=0" % (rc["atomic_inc"] + rc["atomic_dec"], rc["inc"], rc["dec"], m["alloc_count"]))
PY
else
  echo "NOTE: no libpionrt_prof.a; skipping --profile=alloc,rc"
fi

# ---------------------------------------------------------------- 2. workspace
W="$TMP_DIR/ws"
mkdir -p "$W/base/src" "$W/mid/src" "$W/app/src"
printf '[package]\nname = "base"\nversion = "0.1.0"\n' > "$W/base/pion.toml"
printf '[package]\nname = "mid"\nversion = "0.1.0"\n\n[dependencies]\nbase = { path = "%s" }\n' "$W/base" > "$W/mid/pion.toml"
printf '[package]\nname = "app"\nversion = "0.1.0"\n\n[dependencies]\nbase = { path = "%s" }\nmid = { path = "%s" }\n' "$W/base" "$W/mid" > "$W/app/pion.toml"
cat > "$W/base/src/lib.pion" <<'EOF'
pub struct Counter {
  pub mut n : Int
}

#thread_local
pub let COUNTER : Counter = Counter::{ n: 0 }

#thread_local
let HIDDEN : Array[Int] = []

pub fn bump() -> Int {
  COUNTER.n = COUNTER.n + 1
  COUNTER.n
}

pub fn remember[T](x : T) -> Int {
  HIDDEN.push(1)
  HIDDEN.length()
}

pub fn f1() -> Int { 1 }

pub fn f2() -> Int { 2 }

pub fn f3() -> Int { 3 }

pub fn f4() -> Int { 4 }
EOF
cat > "$W/mid/src/lib.pion" <<'EOF'
import "base"

pub use base::COUNTER as MID_COUNTER

pub fn mid_read() -> Int {
  base::COUNTER.n
}
EOF
cat > "$W/app/src/main.pion" <<'EOF'
import "base"
import "mid"

fn one(tid : Int) -> Int {
  let mut i = 0
  while i < 100 {
    let _ = base::bump()
    i = i + 1
  }
  mid::MID_COUNTER.n = mid::MID_COUNTER.n + tid
  let r = base::remember(tid) + base::remember("x")
  if mid::mid_read() == 100 + tid && r == 3 { 1 } else { 0 }
}

pub fn main(w : World) -> Int {
  let ok = AtomicInt::new(0)
  scope(w, fn(s : Scope) -> Unit {
    let mut t = 0
    while t < 8 {
      let tid = t
      spawn(s, fn() -> Unit {
        let _ = ok.fetch_add(one(tid))
      })
      t = t + 1
    }
  })
  let m = one(50)
  io_println(w, "ok=" + ok.load().to_string() + " main=" + m.to_string() + " c=" + mid::MID_COUNTER.n.to_string())
  0
}
EOF
EXPECT_WS="ok=8 main=1 c=150"
OUT_CHK="$(PION_CACHE_DIR="$CAS_DIR/ws" "$PIONC" check --json "$W/app")"
printf '%s' "$OUT_CHK" | grep -q '"ok":true' || { echo "FAIL: thread_local workspace check: $OUT_CHK" >&2; exit 1; }
OUT="$(PION_CACHE_DIR="$CAS_DIR/ws" "$PIONC" run "$W/app")" || fail_rc "workspace cold" $?
check_out "workspace cold" "$EXPECT_WS" "$OUT"
OUT="$(PION_CACHE_DIR="$CAS_DIR/ws" "$PIONC" run "$W/app")" || fail_rc "workspace warm" $?
check_out "workspace warm" "$EXPECT_WS" "$OUT"
OUT="$(PION_STRICT_STUB=1 PION_CACHE_DIR="$CAS_DIR/ws_strict" "$PIONC" run --release "$W/app")" || fail_rc "workspace strict stub" $?
check_out "workspace strict stub" "$EXPECT_WS" "$OUT"

# ---------------------------------------------------------------- 3. value kinds
cat > "$TMP_DIR/kinds.pion" <<'EOF'
struct Node {
  mut v : Int
}

val struct Pt {
  x : Int
  y : Int
}

val struct Big {
  a : Int64
  b : Int64
  c : Int64
}

#thread_local
let T_INT : Int = -7

#thread_local
let T_I64 : Int64 = 1L << 40L

#thread_local
let T_F32 : Float = 2.5

#thread_local
let T_F64 : Double = -0.125

#thread_local
let T_BOOL : Bool = true

#thread_local
let T_UNIT : Unit = ()

#thread_local
let T_CHAR : Char = 'z'

#thread_local
let T_NODE : Node = Node::{ v: 3 }

#thread_local
let T_ARR : Array[Int] = [1, 2, 3]

#thread_local
let T_MAP : Map[String, Int] = Map([("a", 1)])

#thread_local
let T_STRONG : Strong[Node] = Strong::new(Node::{ v: 9 })

#thread_local
let T_WEAK : Weak[Node] = T_STRONG.downgrade()

#thread_local
let T_OPT : Option[String] = Some("opt")

#thread_local
let T_NONE : Option[String] = None

#thread_local
let T_PT : Pt = Pt::{ x: 4, y: -5 }

#thread_local
let T_BIG : Big = Big::{ a: 1L, b: 2L, c: 3L }

pub fn main(world : World) -> Int {
  T_NODE.v = T_NODE.v + 1
  T_ARR.push(4)
  T_MAP.set("b", 2)
  let s = T_STRONG.get()
  s.v = s.v + 1
  let w_alive = match T_WEAK.upgrade() {
    Some(n) => n.v
    None => -1
  }
  let o = match T_OPT {
    Some(x) => x
    None => "none"
  }
  let n = match T_NONE {
    Some(x) => x
    None => "none"
  }
  let _u = T_UNIT
  io_println(world, T_INT.to_string() + " " + T_I64.to_string() + " " + T_F32.to_double().to_string() + " " + T_F64.to_string() + " " + T_BOOL.to_string() + " " + T_CHAR.to_string())
  io_println(world, T_NODE.v.to_string() + " " + T_ARR.length().to_string() + " " + T_MAP.length().to_string() + " " + T_STRONG.get().v.to_string() + " " + w_alive.to_string())
  io_println(world, o + " " + n + " " + T_PT.x.to_string() + "," + T_PT.y.to_string() + " " + (T_BIG.a + T_BIG.b + T_BIG.c).to_string())
  0
}
EOF
EXPECT_KINDS="$(printf '%s\n%s\n%s' '-7 1099511627776 2.5 -0.125 true z' '4 4 2 10 10' 'opt none 4,-5 6')"
OUT="$("$PIONC" run "$TMP_DIR/kinds.pion")" || fail_rc "kinds dev" $?
check_out "kinds dev" "$EXPECT_KINDS" "$OUT"
OUT="$(PION_CACHE_DIR="$CAS_DIR/rel" "$PIONC" run --release "$TMP_DIR/kinds.pion")" || fail_rc "kinds release" $?
check_out "kinds release" "$EXPECT_KINDS" "$OUT"
if [ "$HAS_NODE" -eq 1 ]; then
  OUT="$(PION_CACHE_DIR="$CAS_DIR/wasm" "$PIONC" run --target wasm32 "$TMP_DIR/kinds.pion")" || fail_rc "kinds wasm32" $?
  check_out "kinds wasm32" "$EXPECT_KINDS" "$OUT"
  # Wasm32 keeps #thread_local in static globals: no new host imports (the
  # recursive-init panic reuses the standard `pion_panic` every panic site uses).
  cat > "$TMP_DIR/imp.pion" <<'EOF'
struct Box {
  mut n : Int
}

#thread_local
let B : Box = Box::{ n: 1 }

pub fn main(world : World) -> Int {
  B.n = B.n + 1
  io_println(world, B.n.to_string())
  0
}
EOF
  sed '/^#thread_local$/d; s/^let B : Box/let B_BOX : Box/; s/B\.n/B_BOX.n/g' "$TMP_DIR/imp.pion" > "$TMP_DIR/imp_plain.pion"
  sed -i.bak 's/  B_BOX.n = B_BOX.n + 1/  let _ = B_BOX.n + 1/' "$TMP_DIR/imp_plain.pion"
  PION_CACHE_DIR="$CAS_DIR/wasm" "$PIONC" build --target wasm32 -o "$TMP_DIR/imp.wasm" "$TMP_DIR/imp.pion"
  PION_CACHE_DIR="$CAS_DIR/wasm" "$PIONC" build --target wasm32 -o "$TMP_DIR/imp_plain.wasm" "$TMP_DIR/imp_plain.pion"
  node -e '
const fs = require("fs");
const imp = (p) => WebAssembly.Module.imports(new WebAssembly.Module(fs.readFileSync(p))).map((i) => i.module + "." + i.name).sort();
const a = imp(process.argv[1]), b = imp(process.argv[2]);
const extra = a.filter((x) => !b.includes(x) && !x.endsWith(".pion_panic"));
if (extra.length) { console.error("FAIL: #thread_local adds Wasm imports: " + extra.join(",")); process.exit(1); }
console.log("thread_local wasm32 imports: " + a.length + " (no new imports)");
' "$TMP_DIR/imp.wasm" "$TMP_DIR/imp_plain.wasm"
fi

# Multi-file package: a binding read from another file.
mkdir -p "$TMP_DIR/mf/src"
printf '[package]\nname = "mf"\nversion = "0.1.0"\n' > "$TMP_DIR/mf/pion.toml"
cat > "$TMP_DIR/mf/src/a.pion" <<'EOF'
pub struct Ctx {
  mut depth : Int
  mut log : Array[String]
}

#thread_local
let CTX : Ctx = Ctx::{ depth: 0, log: [] }

#thread_local
let K : Int = 5

let NORMAL : Int = 3
EOF
cat > "$TMP_DIR/mf/src/main.pion" <<'EOF'
fn push(s : String) -> Unit {
  CTX.depth = CTX.depth + 1
  CTX.log.push(s)
}

pub fn main(w : World) -> Int {
  push("a")
  push("b")
  let total = AtomicInt::new(0)
  scope(w, fn(s : Scope) -> Unit {
    let mut t = 0
    while t < 4 {
      spawn(s, fn() -> Unit {
        push("x")
        let _ = total.fetch_add(CTX.depth + K + NORMAL)
      })
      t = t + 1
    }
  })
  io_println(w, CTX.depth.to_string() + " " + CTX.log.length().to_string() + " " + total.load().to_string())
  0
}
EOF
OUT="$(PION_CACHE_DIR="$CAS_DIR/mf" "$PIONC" run "$TMP_DIR/mf")" || fail_rc "multi-file" $?
check_out "multi-file" "2 2 36" "$OUT"
OUT="$(PION_CACHE_DIR="$CAS_DIR/mf" "$PIONC" run "$TMP_DIR/mf")" || fail_rc "multi-file warm" $?
check_out "multi-file warm" "2 2 36" "$OUT"

# Multi-file closure case, cold then warm after editing the constant it reads.
mkdir -p "$TMP_DIR/clmf/src"
printf '[package]\nname = "clmf"\nversion = "0.1.0"\n' > "$TMP_DIR/clmf/pion.toml"
printf 'let A : Int = F(1)\n\npub fn main(w : World) -> Int {\n  io_println(w, A.to_string() + " " + Z.to_string())\n  0\n}\n' > "$TMP_DIR/clmf/src/a.pion"
printf '#thread_local\nlet F : (Int) -> Int = fn(x : Int) -> Int { x + Z }\n' > "$TMP_DIR/clmf/src/b.pion"
printf 'let Z : Int = make()\n\nfn make() -> Int {\n  41\n}\n' > "$TMP_DIR/clmf/src/c.pion"
OUT="$(PION_CACHE_DIR="$CAS_DIR/clmf" "$PIONC" run "$TMP_DIR/clmf")" || fail_rc "clmf cold" $?
check_out "clmf cold" "42 41" "$OUT"
printf 'let Z : Int = make()\n\nfn make() -> Int {\n  43\n}\n' > "$TMP_DIR/clmf/src/c.pion"
OUT="$(PION_CACHE_DIR="$CAS_DIR/clmf" "$PIONC" run "$TMP_DIR/clmf")" || fail_rc "clmf warm edit" $?
check_out "clmf warm edit" "44 43" "$OUT"
if [ "$HAS_NODE" -eq 1 ]; then
  OUT="$(PION_CACHE_DIR="$CAS_DIR/clmfw" "$PIONC" run --target wasm32 "$TMP_DIR/clmf")" || fail_rc "clmf wasm32" $?
  check_out "clmf wasm32" "44 43" "$OUT"
fi

# ---------------------------------------------------------------- 4. recursion
wf > "$TMP_DIR/rec.pion" <<'EOF'
#thread_local
let A : Int = b_plus_one()

fn b_plus_one() -> Int {
  A + 1
}

pub fn main(world : World) -> Int {
  io_println(world, A.to_string())
  0
}
EOF
for T in native wasm32; do
  if [ "$T" = wasm32 ] && [ "$HAS_NODE" -eq 0 ]; then continue; fi
  RC=0
  if [ "$T" = native ]; then
    "$PIONC" run "$TMP_DIR/rec.pion" > "$TMP_DIR/rec.out" 2>&1 || RC=$?
  else
    PION_CACHE_DIR="$CAS_DIR/wasm" "$PIONC" run --target wasm32 "$TMP_DIR/rec.pion" > "$TMP_DIR/rec.out" 2>&1 || RC=$?
  fi
  if [ "$RC" -eq 0 ] || ! grep -q '#thread_local reentry' "$TMP_DIR/rec.out"; then
    echo "FAIL: thread_local recursive init ($T) did not panic (rc=$RC): $(cat "$TMP_DIR/rec.out")" >&2
    exit 1
  fi
done

# ---------------------------------------------------------------- 4b. borrowed reads
# Reads borrow the slot's value and reuse a dominating read in the function;
# every ownership transfer still retains (values outlive their worker thread),
# and a read on an untaken path never initializes the binding.
EXPECT_BORROW="untaken: u=0 inits=0 then v=2000 inits=100
after untaken if: a=0 z=0 inits=1,0
lazy taken: c=1000 d=3000 hits=3
match: 1 1 5
rec: 6 hits=6
reassign: 706 name=name-100
arr_mut: 5 7
sink: 4 name-100 box-2 map=name-100
threads: names=8 len=52 own_ids=4 readers>0=true
main: id=1 hits=6 name-100 box-2"
OUT="$(PION_CACHE_DIR="$CAS_DIR/dev" "$PIONC" run "$CASES/borrow.pion")" || fail_rc "borrow dev" $?
check_out "borrow dev" "$EXPECT_BORROW" "$OUT"
OUT="$(PION_CACHE_DIR="$CAS_DIR/rel" "$PIONC" run --release "$CASES/borrow.pion")" || fail_rc "borrow release" $?
check_out "borrow release" "$EXPECT_BORROW" "$OUT"
# Wasm32 is single-threaded: drop section 3 (the workers) of the program.
awk '/^  \/\/ 3\. /{skip=1} /^  \/\/ 4\. /{skip=0} !skip' "$CASES/borrow.pion" > "$TMP_DIR/borrow_st.pion"
EXPECT_BORROW_ST="$(printf '%s\n' "$EXPECT_BORROW" | grep -v '^threads: ')"
if [ "$HAS_NODE" -eq 1 ]; then
  OUT="$(PION_CACHE_DIR="$CAS_DIR/wasm" "$PIONC" run --target wasm32 "$TMP_DIR/borrow_st.pion")" || fail_rc "borrow wasm32" $?
  check_out "borrow wasm32" "$EXPECT_BORROW_ST" "$OUT"
  OUT="$(PION_CACHE_DIR="$CAS_DIR/wasm" "$PIONC" run --target wasm32 --release "$TMP_DIR/borrow_st.pion")" || fail_rc "borrow wasm32 release" $?
  check_out "borrow wasm32 release" "$EXPECT_BORROW_ST" "$OUT"
fi
# Re-entering through a function after an earlier (reused) read still panics.
for T in "" "--target wasm32"; do
  if [ -n "$T" ] && [ "$HAS_NODE" -ne 1 ]; then continue; fi
  RC=0
  # shellcheck disable=SC2086
  OUT="$(PION_CACHE_DIR="$CAS_DIR/wasm" "$PIONC" run $T "$CASES/reentry_via_fn.pion" 2>&1)" || RC=$?
  if [ "$RC" -eq 0 ] || ! printf '%s' "$OUT" | grep -q '#thread_local reentry'; then
    echo "FAIL: thread_local reentry_via_fn $T must panic: $OUT" >&2
    exit 1
  fi
done

# ---------------------------------------------------------------- 5. sanitizers
for KIND in address thread; do
  if [ "$KIND" = address ] && [ "$HAVE_TL_ASAN" = 0 ]; then continue; fi
  if [ "$KIND" = thread ] && [ "$HAVE_TL_TSAN" = 0 ]; then continue; fi
  CC="$FIX_DIR/cc_$KIND.sh" PION_RT_LIB="$FIX_DIR/libpionrt_$KIND.a" PION_CACHE_DIR="$CAS_DIR/$KIND" \
    "$PIONC" build --release -o "$TMP_DIR/mt_$KIND" "$FIX_DIR/mt.pion"
  OUT="$(ASAN_OPTIONS=detect_leaks=$LSAN "$TMP_DIR/mt_$KIND")" || fail_rc "mt $KIND" $?
  check_out "mt $KIND" "$EXPECT_MT" "$OUT"
  CC="$FIX_DIR/cc_$KIND.sh" PION_RT_LIB="$FIX_DIR/libpionrt_$KIND.a" PION_CACHE_DIR="$CAS_DIR/$KIND" \
    "$PIONC" build -o "$TMP_DIR/borrow_$KIND" "$CASES/borrow.pion"
  OUT="$(ASAN_OPTIONS=detect_leaks=$LSAN "$TMP_DIR/borrow_$KIND")" || fail_rc "borrow $KIND" $?
  check_out "borrow $KIND" "$EXPECT_BORROW" "$OUT"
done
}

tl_group_b() {
  TMP_DIR="$TMP_DIR/tl_b"
  CAS_DIR="$TMP_DIR/cas"
  mkdir -p "$CAS_DIR/ord" "$CAS_DIR/ordw"
  export PION_CACHE_DIR="$CAS_DIR/ord"

# Constants that read a #thread_local (directly or through a function) are
# ordered after what its initializer reads, in one file or across files;
# A -> TL -> A is E_CONST_CYCLE; a read in a pure Wasm32 initializer keeps its
# side effect.
cat > "$TMP_DIR/ord1.pion" <<'EOF'
let A : Int = TL.length()

#thread_local
let TL : String = B

let B : String = "hello" + " world"

pub fn main(world : World) -> Int {
  io_println(world, A.to_string())
  0
}
EOF
cat > "$TMP_DIR/ord2.pion" <<'EOF'
let A : Int = f()

fn f() -> Int {
  TL.length()
}

#thread_local
let TL : String = B

let B : String = "hello" + " world"

pub fn main(world : World) -> Int {
  io_println(world, A.to_string())
  0
}
EOF
cat > "$TMP_DIR/side.pion" <<'EOF'
struct Counter {
  mut n : Int
}

#thread_local
let C : Counter = Counter::{ n: 0 }

fn bump() -> Int {
  C.n = C.n + 1
  8
}

#thread_local
let T : Int = bump()

let A : Int = T

pub fn main(world : World) -> Int {
  io_println(world, C.n.to_string())
  0
}
EOF
mkdir -p "$TMP_DIR/ordmf/src"
printf '[package]\nname = "ordmf"\nversion = "0.1.0"\n' > "$TMP_DIR/ordmf/pion.toml"
printf 'let A : Int = f()\n\nfn f() -> Int {\n  TL.length()\n}\n' > "$TMP_DIR/ordmf/src/a.pion"
printf '#thread_local\nlet TL : String = B\n' > "$TMP_DIR/ordmf/src/b.pion"
printf 'let B : String = "hello" + " world"\n\npub fn main(world : World) -> Int {\n  io_println(world, A.to_string())\n  0\n}\n' > "$TMP_DIR/ordmf/src/c.pion"
for P in ord1.pion ord2.pion side.pion ordmf; do
  if [ "$P" = side.pion ]; then WANT=1; else WANT=11; fi
  SRC="$TMP_DIR/$P"
  OUT="$(PION_CACHE_DIR="$CAS_DIR/ord" "$PIONC" run "$SRC")" || fail_rc "$P dev" $?
  check_out "$P dev" "$WANT" "$OUT"
  OUT="$(PION_CACHE_DIR="$CAS_DIR/ord" "$PIONC" run --release "$SRC")" || fail_rc "$P release" $?
  check_out "$P release" "$WANT" "$OUT"
  if [ "$HAS_NODE" -eq 1 ]; then
    OUT="$(PION_CACHE_DIR="$CAS_DIR/ordw" "$PIONC" run --target wasm32 "$SRC")" || fail_rc "$P wasm32" $?
    check_out "$P wasm32" "$WANT" "$OUT"
    OUT="$(PION_CACHE_DIR="$CAS_DIR/ordw" "$PIONC" run --target wasm32 --release "$SRC")" || fail_rc "$P wasm32 release" $?
    check_out "$P wasm32 release" "$WANT" "$OUT"
  fi
done
# Reads through default arguments, closures / function aliases held in a
# binding, and functions handed to a callee also order (and cycle-check) the
# constants; an explicit argument skips the default.
for C in default_arg:41 closure_call:42 alias_call:42 default_in_init:41 invoke_arg:41 explicit_arg:7; do
  N="${C%%:*}"
  A="${C#*:}"
  if [ "$N" = explicit_arg ]; then WANT="$A"; else WANT="$A 41"; fi
  OUT="$(PION_CACHE_DIR="$CAS_DIR/ord" "$PIONC" run "$CASES/$N.pion")" || fail_rc "$N dev" $?
  check_out "$N dev" "$WANT" "$OUT"
  OUT="$(PION_CACHE_DIR="$CAS_DIR/ord" "$PIONC" run --release "$CASES/$N.pion")" || fail_rc "$N release" $?
  check_out "$N release" "$WANT" "$OUT"
  if [ "$HAS_NODE" -eq 1 ]; then
    OUT="$(PION_CACHE_DIR="$CAS_DIR/ordw" "$PIONC" run --target wasm32 "$CASES/$N.pion")" || fail_rc "$N wasm32" $?
    check_out "$N wasm32" "$WANT" "$OUT"
    OUT="$(PION_CACHE_DIR="$CAS_DIR/ordw" "$PIONC" run --target wasm32 --release "$CASES/$N.pion")" || fail_rc "$N wasm32 release" $?
    check_out "$N wasm32 release" "$WANT" "$OUT"
  fi
done
for N in cycle_default_arg cycle_closure; do
  RC=0
  OUT="$("$PIONC" check --json "$CASES/$N.pion" 2>&1)" || RC=$?
  if [ "$RC" -eq 0 ] || ! printf '%s' "$OUT" | grep -q '"code":"E_CONST_CYCLE"'; then
    echo "FAIL: thread_local $N must be E_CONST_CYCLE: $OUT" >&2
    exit 1
  fi
done
# Incremental: an edit to the file holding A keeps the order.
printf '// edit\n' >> "$TMP_DIR/ordmf/src/a.pion"
OUT="$(PION_CACHE_DIR="$CAS_DIR/ord" "$PIONC" run "$TMP_DIR/ordmf")" || fail_rc "ordmf warm edit" $?
check_out "ordmf warm edit" "11" "$OUT"
printf 'let A : String = TL\n\n#thread_local\nlet TL : String = A\n\npub fn main(world : World) -> Int {\n  io_println(world, A)\n  0\n}\n' > "$TMP_DIR/cyc.pion"
RC=0
OUT="$("$PIONC" check --json "$TMP_DIR/cyc.pion" 2>&1)" || RC=$?
if [ "$RC" -eq 0 ] || ! printf '%s' "$OUT" | grep -q '"code":"E_CONST_CYCLE"'; then
  echo "FAIL: thread_local A -> TL -> A must be E_CONST_CYCLE: $OUT" >&2
  exit 1
fi
}

e2e_pair tl_group_a tl_group_b

echo "[PASS] thread_local (MT isolation + 0 freeze + exit drops, workspace pub/pub use/generic, all value kinds native/release/wasm32, multi-file, recursive-init panic, borrowed reads, ASan + TSan)"
