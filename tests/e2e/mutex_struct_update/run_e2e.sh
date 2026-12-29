#!/bin/sh
# `Mutex[MutableStruct]`, `m.unlock(v)`, `m.update(f)`, `m.replace_with(f)` and `m.replace(v)` under real OS threads
# (dev, --release, ASan, TSan) and on Wasm32, plus `pionc lint`'s
# `L_MUTEX_LOCK_UNBALANCED`.
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
CAS_DIR="$TMP_DIR/cas"
mkdir -p "$CAS_DIR"
export PION_CACHE_DIR="$CAS_DIR/dev"

cat > "$TMP_DIR/mx.pion" <<'EOF'
struct Inner {
  mut name : String
  mut tags : Array[String]
}

struct Stats {
  mut hits : Int64
  mut last : String
  mut inner : Inner
  log : Array[String]
  by_key : Map[String, Int]
}

fn bump(mut n : Int64, mut s : String, id : Int) -> Unit {
  n = n + 1L
  s = "m" + id.to_string()
}

pub fn main(world : World) -> Int {
  let st = Stats::{ hits: 0L, last: "", inner: Inner::{ name: "", tags: [] }, log: [], by_key: Map::new() }
  let m : Mutex[Stats] = Mutex::new(move st)
  let rows : Mutex[Array[Inner]] = Mutex::new([])
  let count : Mutex[Int] = Mutex::new(0)
  let text : Mutex[String] = Mutex::new("")
  let raced : Mutex[String] = Mutex::new("mx_init_payload")
  let raced_reads = AtomicInt::new(0)
  let workers = 6
  let iters = 1500
  scope(world, fn(s : Scope) -> Unit {
    let mut w = 0
    while w < workers {
      let id = w
      spawn(s, fn() -> Unit {
        let mut i = 0
        while i < iters {
          let key = "k" + (i % 7).to_string()
          // Standalone unlocked `m.set(...)` racing with zero-RC `with_lock` readers
          // and in-lock `m.set(...)` (regression for unlocked set UAF/double-free).
          if id % 3 == 0 {
            raced.set("mx_set_" + id.to_string() + "_" + i.to_string())
          } else if id % 3 == 1 {
            let n = raced.with_lock(fn(rs : String) -> Int { rs.length() })
            if n >= 7 {
              let _ = raced_reads.fetch_add(1)
            }
          } else {
            let cur = raced.lock()
            if cur.length() >= 7 {
              raced.set("mx_lk_" + id.to_string() + "_" + i.to_string())
              let _ = raced_reads.fetch_add(1)
            }
            raced.unlock()
          }
          // Field writes of a frozen struct: scalars, Strings, nested structs, containers.
          m.with_lock(fn(v : Stats) -> Unit {
            v.hits = v.hits + 1L
            v.last = "w" + id.to_string() + ":" + i.to_string()
            v.inner.name = v.last + "!"
            if i % 50 == 0 {
              v.log.push(v.last)
              v.inner.tags.push(key)
              v.inner = Inner::{ name: v.inner.name, tags: v.inner.tags.copy() }
            }
            v.by_key.set(key, v.by_key.get(key).unwrap_or(0) + 1)
          })
          // `mut` write-back into fields inside `update` (store + release in one step).
          m.update(fn(g0 : Stats) -> Stats {
            let mut g = g0
            bump(mut g.hits, mut g.last, id)
            g0
          })
          rows.with_lock(fn(rs : Array[Inner]) -> Unit {
            if rs.length() < 32 {
              rs.push(Inner::{ name: key, tags: [] })
            } else {
              rs[i % 32].name = key + "x"
              rs[i % 32].tags.push(key)
              if rs[i % 32].tags.length() > 8 {
                rs[i % 32].tags = []
              }
            }
          })
          count.update(fn(c : Int) -> Int { c + 1 })
          if i % 100 == 0 {
            text.update(fn(t : String) -> String { t + "." })
            let c = count.lock()
            count.unlock(c + 1000)
          }
          i = i + 1
        }
      })
      w = w + 1
    }
  })
  let hits = m.with_lock(fn(v : Stats) -> Int64 { v.hits })
  let nlog = m.with_lock(fn(v : Stats) -> Int { v.log.length() })
  let ntags = m.with_lock(fn(v : Stats) -> Int { v.inner.tags.length() })
  let total = m.with_lock(fn(v : Stats) -> Int {
    let mut t = 0
    for k in v.by_key.keys() {
      t = t + v.by_key.get(k).unwrap_or(0)
    }
    t
  })
  let last_ok = m.with_lock(fn(v : Stats) -> Bool { v.last.starts_with("m") && v.inner.name.ends_with("!") })
  let nrows = rows.with_lock(fn(rs : Array[Inner]) -> Int { rs.length() })
  let c = count.with_lock(fn(x : Int) -> Int { x })
  let tl = text.with_lock(fn(t : String) -> Int { t.length() })
  let rr = raced_reads.load()
  io_println(
    world,
    "MX hits=" + hits.to_string() + " log=" + nlog.to_string() + " tags=" + ntags.to_string() + " total=" +
    total.to_string() + " last_ok=" + last_ok.to_string() + " rows=" + nrows.to_string() + " count=" +
    c.to_string() + " text=" + tl.to_string() + " raced=" + rr.to_string(),
  )
  0
}
EOF
EXPECT="MX hits=18000 log=180 tags=180 total=9000 last_ok=true rows=32 count=99000 text=90 raced=6000"

check_out() {
  if [ "$2" != "$EXPECT" ]; then
    echo "FAIL: mutex_struct_update $1 output mismatch: $2" >&2
    exit 1
  fi
  echo "mutex_struct_update $1 -> $2"
}

check_out dev "$("$PIONC" run "$TMP_DIR/mx.pion")"
PION_CACHE_DIR="$CAS_DIR/rel" "$PIONC" build --release -o "$TMP_DIR/mx_rel" "$TMP_DIR/mx.pion"
check_out release "$("$TMP_DIR/mx_rel")"
if command -v node >/dev/null 2>&1; then
  check_out wasm32 "$(PION_CACHE_DIR="$CAS_DIR/wasm" "$PIONC" run --target wasm32 "$TMP_DIR/mx.pion")"
else
  echo "NOTE: node unavailable; skipping wasm32 run"
fi

CC_BIN="${CC:-cc}"
for KIND in address thread; do
  if CC="$CC_BIN" sh "$ROOT_DIR/scripts/san-rt.sh" "$KIND" "$TMP_DIR/libpionrt_$KIND.a"; then
    printf '#!/bin/sh\nexec "%s" -fsanitize=%s "$@"\n' "$CC_BIN" "$KIND" > "$TMP_DIR/cc_$KIND.sh"
    chmod +x "$TMP_DIR/cc_$KIND.sh"
    CC="$TMP_DIR/cc_$KIND.sh" PION_RT_LIB="$TMP_DIR/libpionrt_$KIND.a" PION_CACHE_DIR="$CAS_DIR/$KIND" \
      "$PIONC" build --release -o "$TMP_DIR/mx_$KIND" "$TMP_DIR/mx.pion"
    check_out "$KIND" "$("$TMP_DIR/mx_$KIND")"
  else
    echo "NOTE: cc -fsanitize=$KIND unavailable; skipping"
  fi
done

# `m.set(...)` inside `with_lock` / `update` (direct, through an alias, a helper or
# a nested closure) replaces the value the callback still borrows. The callback
# keeps its own reference until it returns.
cat > "$TMP_DIR/inset.pion" <<'EOF'
struct St {
  mut xs : Array[Int]
  mut name : String
}

fn swap_it(m : Mutex[Array[Int]]) -> Unit { m.set([]) }

fn call_it(f : () -> Unit) -> Unit { f() }

fn grow(v : Array[Int], n : Int) -> Int {
  let mut i = 0
  while i < n {
    v.push(i)
    i = i + 1
  }
  v.length()
}

pub fn main(world : World) -> Int {
  let m : Mutex[Array[Int]] = Mutex::new([1, 2, 3])
  let a = m.with_lock(fn(v : Array[Int]) -> Int { m.set([]); v.push(1); grow(v, 9) })
  let b = m.with_lock(fn(v : Array[Int]) -> Int { swap_it(m); grow(v, 9) })
  let n = m
  let c = m.with_lock(fn(v : Array[Int]) -> Int { n.set([9]); grow(v, 9) })
  let d = m.with_lock(fn(v : Array[Int]) -> Int { call_it(fn() { m.set([7, 7]) }); grow(v, 9) })
  let e = m.with_lock(fn(v : Array[Int]) -> Int { m.set([5]); grow(v, 9) })
  m.update(fn(v : Array[Int]) -> Array[Int] { m.set([1, 1, 1, 1]); v.push(8); v })
  let f = m.with_lock(fn(v : Array[Int]) -> Int { v.length() })
  let q : Mutex[St] = Mutex::new(St::{ xs: [1], name: "a" + f.to_string() })
  let g = q.with_lock(fn(s : St) -> String {
    let ys = s.xs
    q.set(St::{ xs: [], name: "b" + f.to_string() })
    ys.push(4)
    s.name = s.name + "z"
    s.name + ys.length().to_string()
  })
  let h = q.with_lock(fn(s : St) -> String { s.name })
  io_println(
    world,
    "INSET " + a.to_string() + "," + b.to_string() + "," + c.to_string() + "," + d.to_string() + "," +
    e.to_string() + "," + f.to_string() + " " + g + " " + h,
  )
  0
}
EOF
INSET_EXPECT="INSET 13,9,9,10,11,2 a2z2 b2"
inset_check() {
  [ "$2" = "$INSET_EXPECT" ] || { echo "FAIL: set inside with_lock $1: $2 (want $INSET_EXPECT)" >&2; exit 1; }
  echo "set inside with_lock $1 -> $2"
}
inset_check dev "$(PION_CACHE_DIR="$CAS_DIR/inset" "$PIONC" run "$TMP_DIR/inset.pion")"
PION_CACHE_DIR="$CAS_DIR/inset" "$PIONC" build --release -o "$TMP_DIR/inset_rel" "$TMP_DIR/inset.pion"
inset_check release "$("$TMP_DIR/inset_rel")"
if [ -x "$TMP_DIR/cc_address.sh" ]; then
  CC="$TMP_DIR/cc_address.sh" PION_RT_LIB="$TMP_DIR/libpionrt_address.a" PION_CACHE_DIR="$CAS_DIR/address" \
    "$PIONC" build --release -o "$TMP_DIR/inset_asan" "$TMP_DIR/inset.pion"
  inset_check asan "$("$TMP_DIR/inset_asan")"
fi
if command -v node >/dev/null 2>&1; then
  inset_check wasm32 "$(PION_CACHE_DIR="$CAS_DIR/inset_w" "$PIONC" run --target wasm32 "$TMP_DIR/inset.pion")"
fi

# `m.unlock(v)` of a counted value by a thread that does not hold `m` aborts at once: it
# neither waits for the holder nor stores `v`. The holder lets go only after a time-out,
# which a correct build never reaches.
cat > "$TMP_DIR/unheld.pion" <<'EOF'
pub fn main(world : World) -> Int {
  let m : Mutex[String] = Mutex::new("a" + 1.to_string())
  let held : Channel[Int] = Channel::new(1)
  let never : Channel[Int] = Channel::new(1)
  scope(world, fn(s : Scope) -> Unit {
    spawn(s, fn() -> Unit {
      ignore(m.lock())
      ignore(held.send(1))
      ignore(never.recv_timeout(20000L))
      io_println(world, "UNHELD waited for the holder")
      m.unlock()
    })
    ignore(held.recv())
    m.unlock("b" + 2.to_string())
    io_println(world, "UNHELD stored")
  })
  0
}
EOF
PION_CACHE_DIR="$CAS_DIR/unheld" "$PIONC" build --release -o "$TMP_DIR/unheld" "$TMP_DIR/unheld.pion"
if UNHELD=$("$TMP_DIR/unheld" 2>&1); then
  echo "FAIL: unlock(v) without the lock returned: $UNHELD" >&2
  exit 1
fi
case "$UNHELD" in
  *UNHELD*) echo "FAIL: unlock(v) without the lock: $UNHELD" >&2; exit 1 ;;
  *"mutex not held"*) echo "unlock(v) without the lock -> aborts at once" ;;
  *) echo "FAIL: unlock(v) without the lock, unexpected output: $UNHELD" >&2; exit 1 ;;
esac

# On Wasm32 the host may catch that trap and call the instance again: the value is the old one.
if command -v node >/dev/null 2>&1; then
  cat > "$TMP_DIR/unheld_w.pion" <<'EOF'
let M : Mutex[String] = Mutex::new("a")

pub extern "C" fn size() -> Int = "size" { M.with_lock(fn(v : String) -> Int { v.length() }) }

pub extern "C" fn put(n : Int) -> Unit = "put" { M.unlock("b" + n.to_string()) }

pub extern "C" fn lock_put(n : Int) -> Unit = "lock_put" {
  ignore(M.lock())
  M.unlock("b" + n.to_string())
}

pub fn main(_world : World) -> Int { 0 }
EOF
  for PROF in "" alloc rc; do
    PION_CACHE_DIR="$CAS_DIR/unheld_w" "$PIONC" build --target wasm32 ${PROF:+--profile=$PROF} \
      -o "$TMP_DIR/unheld_w$PROF.wasm" "$TMP_DIR/unheld_w.pion"
  done
  node --input-type=module -e '
    import fs from "node:fs";
    import { pathToFileURL } from "node:url";
    const [dir, ...rts] = process.argv.slice(1);
    for (const path of rts) for (const prof of ["", "alloc", "rc"]) {
      const { createPionRuntime } = await import(pathToFileURL(path).href);
      const rt = createPionRuntime({});
      const { instance } = await WebAssembly.instantiate(fs.readFileSync(`${dir}/unheld_w${prof}.wasm`), rt.imports);
      const e = instance.exports, what = `${path.split("/").pop()} ${prof || "plain"}`;
      rt.bindExports(e);
      const first = e.size();
      let trap = null;
      try { e.put(22); } catch (err) { trap = err; }
      const after = e.size();
      e.lock_put(333);
      if (first !== 1 || !(trap instanceof WebAssembly.RuntimeError) || after !== 1 || e.size() !== 4)
        throw new Error(`${what}: ${first}, ${trap}, ${after}, ${e.size()}`);
      console.log(`unlock(v) without the lock wasm32 (${what}) -> traps, value kept`);
    }
  ' "$TMP_DIR" "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$ROOT_DIR/runtime/pion_wasm_rt_web.mjs"
fi

# `m.replace_with(f)`: each call hands out exactly the value it replaced, under
# contention and on every return path, and a `set` in the callback keeps it alive.
cat > "$TMP_DIR/replace.pion" <<'EOF'
struct Job {
  mut ids : Array[Int]
  name : String
}

fn poke(m : Mutex[Job]) -> Unit { m.set(Job::{ ids: [], name: "poked" }) }

fn fresh() -> Mutex[Array[String]] { let m = Mutex::new([]); return m }

fn via(m : Mutex[String], f : (String) -> (String, String)) -> String { m.replace_with(f) }

pub fn main(world : World) -> Int {
  let queue = fresh()
  let ticket : Mutex[String] = Mutex::new("t0")
  let job : Mutex[Job] = Mutex::new(Job::{ ids: [], name: "j" })
  let drained = AtomicInt::new(0)
  let links = AtomicInt::new(0)
  let jobs = AtomicInt::new(0)
  scope(world, fn(s : Scope) -> Unit {
    for n = 0; n < 4; n = n + 1 {
      let id = n
      spawn(s, fn() -> Unit {
        for i = 0; i < 1000; i = i + 1 {
          queue.with_lock(fn(q) { q.push(id.to_string() + ":" + i.to_string()) })
          if i % 3 == 0 {
            let got = queue.replace_with(fn(q) {
              if q.is_empty() { return (q, 0) }
              ([], q.length())
            })
            ignore(drained.fetch_add(got))
          }
          let old = ticket.replace_with(fn(t) { ("t" + (t.length() % 9).to_string() + t.slice(0, 1), t) })
          if old.starts_with("t") { ignore(links.fetch_add(1)) }
          let done = job.replace_with(fn(j) {
            match j.ids.length() {
              0 => (Job::{ ids: [id], name: j.name + "" }, 0)
              8 => (Job::{ ids: [], name: "j" }, 8)
              k => { j.ids.push(k); (j, 0) }
            }
          })
          ignore(jobs.fetch_add(done))
        }
      })
    }
  })
  let left = queue.replace_with(fn(q) { ([], q.length()) })
  let jobs_left = job.with_lock(fn(j) { j.ids.length() })
  let kept = job.replace_with(fn(j) {
    poke(job)
    j.ids.push(1)
    (j, j.name + j.ids.length().to_string())
  })
  let gone = job.replace_with(fn(j) { job.set(Job::{ ids: [9], name: "x" }); (Job::{ ids: [1, 2], name: j.name + "!" }, j.name) })
  let last = job.with_lock(fn(j) { j.name + j.ids.length().to_string() })
  let f = fn(t : String) -> (String, String) { ("[" + t.length().to_string() + "]", "f" + t.length().to_string()) }
  let g = via(ticket, f) + ticket.with_lock(fn(t) { t })
  let step : Mutex[Int] = Mutex::new(7)
  let p = step.replace_with(fn(x) { if x == 7 { return (x + 1, x * 2) }; (0, 0) }) * 100 + step.replace_with(fn(x) { (x + 1, x) })
  io_println(
    world,
    "RW drained=" + (drained.load() + left).to_string() + " links=" + links.load().to_string() + " jobs=" +
    ((jobs.load() / 8 * 9) + jobs_left).to_string() + " " + (kept.length() - jobs_left.to_string().length()).to_string() + " " + gone + " " + last + " " + g + " " + p.to_string(),
  )
  0
}
EOF
RW_EXPECT="RW drained=4000 links=4000 jobs=4000 1 j j!2 f3[3] 1408"
rw_check() {
  [ "$2" = "$RW_EXPECT" ] || { echo "FAIL: replace_with $1: $2 (want $RW_EXPECT)" >&2; exit 1; }
  echo "replace_with $1 -> $2"
}
rw_check dev "$(PION_CACHE_DIR="$CAS_DIR/rw" "$PIONC" run "$TMP_DIR/replace.pion")"
PION_CACHE_DIR="$CAS_DIR/rw" "$PIONC" build --release -o "$TMP_DIR/replace_rel" "$TMP_DIR/replace.pion"
rw_check release "$("$TMP_DIR/replace_rel")"
for KIND in address thread; do
  if [ -x "$TMP_DIR/cc_$KIND.sh" ]; then
    CC="$TMP_DIR/cc_$KIND.sh" PION_RT_LIB="$TMP_DIR/libpionrt_$KIND.a" PION_CACHE_DIR="$CAS_DIR/$KIND" \
      "$PIONC" build --release -o "$TMP_DIR/replace_$KIND" "$TMP_DIR/replace.pion"
    rw_check "$KIND" "$("$TMP_DIR/replace_$KIND")"
  fi
done
if command -v node >/dev/null 2>&1; then
  rw_check wasm32 "$(PION_CACHE_DIR="$CAS_DIR/rw_w" "$PIONC" run --target wasm32 "$TMP_DIR/replace.pion")"
fi

# `m.replace(v)` and `m.replace_with(fn(q) { ([], q) })` hand out the old value itself: the
# taker owns it alone, changes it off the lock and may put it back. `grow` is called from a
# lock callback (which only cares about the mutex) and from a loop that reads what it moves.
cat > "$TMP_DIR/swap.pion" <<'EOF'
struct Job { mut ids : Array[Int], mut tag : String }

fn grow(a : Array[String], n : Int) -> Int { a.push("g" + n.to_string()); a.length() }

fn locked(m : Mutex[Array[String]], log : Array[Array[Int]]) -> Int {
  m.with_lock(fn(v) { log.push([v.length()]); grow(v, 0) })
}

fn looped(a : Array[String]) -> Int {
  let mut n = 0
  for i in 0..200 {
    let s = a[0]
    n = n + grow(a, i) - a.length() + s.length()
    if i % 50 == 49 { a.clear(); a.push("h" + i.to_string()) }
  }
  n
}

pub fn main(world : World) -> Int {
  let queue : Mutex[Array[String]] = Mutex::new([])
  let slot : Mutex[Option[Array[Int]]] = Mutex::new(None)
  let job : Mutex[Job] = Mutex::new(Job::{ ids: [], tag: "t" })
  let seen = AtomicInt::new(0)
  let sum = AtomicInt::new(0)
  scope(world, fn(s : Scope) -> Unit {
    for n = 0; n < 4; n = n + 1 {
      let id = n
      spawn(s, fn() -> Unit {
        for i = 0; i < 500; i = i + 1 {
          queue.with_lock(fn(q) { q.push(id.to_string() + ":" + i.to_string()) })
          let mine = if i % 2 == 0 {
            queue.replace([])
          } else {
            queue.replace_with(fn(q) { if q.length() < 3 { (q, []) } else { ([], q) } })
          }
          ignore(seen.fetch_add(mine.length()))
          mine.push("own")
          mine[0] = mine[0] + "!"
          match slot.replace(Some([i, 1])) {
            Some(xs) => { xs.push(1); ignore(sum.fetch_add(xs.length())) }
            None => ()
          }
          let old = job.replace(Job::{ ids: [id], tag: "j" + i.to_string() })
          old.tag = old.tag + "x"
          job.set(move old)
        }
      })
    }
  })
  let left = queue.replace([])
  let last = slot.replace(None).unwrap_or([]).length()
  let gone = slot.replace_with(fn(v) { (Some([1]), v) }) is None
  let back = queue.replace(["b"])
  back.push("c")
  queue.set(move back)
  let log : Array[Array[Int]] = []
  let k = locked(queue, log) * 10 + log[0][0]
  let j = job.replace(Job::{ ids: [], tag: "" })
  j.ids.push(1)
  j.tag = "z"
  io_println(
    world,
    "SW seen=" + (seen.load() + left.length()).to_string() + " sum=" + (sum.load() + last + 1).to_string() + " " +
    gone.to_string() + " " + k.to_string() + " " + looped(["h" + last.to_string()]).to_string() + " " + j.tag,
  )
  0
}
EOF
SW_EXPECT="SW seen=2000 sum=6000 true 21 600 z"
sw_check() {
  [ "$2" = "$SW_EXPECT" ] || { echo "FAIL: replace $1: $2 (want $SW_EXPECT)" >&2; exit 1; }
  echo "replace $1 -> $2"
}
sw_check dev "$(PION_CACHE_DIR="$CAS_DIR/rw" "$PIONC" run "$TMP_DIR/swap.pion")"
PION_CACHE_DIR="$CAS_DIR/rw" "$PIONC" build --release -o "$TMP_DIR/swap_rel" "$TMP_DIR/swap.pion"
sw_check release "$("$TMP_DIR/swap_rel")"
for KIND in address thread; do
  if [ -x "$TMP_DIR/cc_$KIND.sh" ]; then
    CC="$TMP_DIR/cc_$KIND.sh" PION_RT_LIB="$TMP_DIR/libpionrt_$KIND.a" PION_CACHE_DIR="$CAS_DIR/$KIND" \
      "$PIONC" build --release -o "$TMP_DIR/swap_$KIND" "$TMP_DIR/swap.pion"
    sw_check "$KIND" "$("$TMP_DIR/swap_$KIND")"
  fi
done
if command -v node >/dev/null 2>&1; then
  sw_check wasm32 "$(PION_CACHE_DIR="$CAS_DIR/rw_w" "$PIONC" run --target wasm32 "$TMP_DIR/swap.pion")"
fi

# Unowned `m.unlock()` and `m.unlock(v)`, and locking a mutex this thread already
# holds, must trap fail-closed on native and Wasm32.
for CASE in unlock_bare unlock_val relock relock_bare relock_inner relock_replace relock_swap; do
  case "$CASE" in
    unlock_bare) CALL="m.unlock()" ;;
    unlock_val) CALL="m.unlock(99)" ;;
    relock) CALL="let _ = m.with_lock(fn(a : Int) -> Int { m.with_lock(fn(b : Int) -> Int { a + b }) })" ;;
    relock_bare) CALL="let _ = m.lock(); let _ = m.lock()" ;;
    relock_replace) CALL="let _ = m.replace_with(fn(a : Int) -> (Int, Int) { (a, m.replace_with(fn(b : Int) -> (Int, Int) { (b, a) })) })" ;;
    relock_swap) CALL="let _ = m.with_lock(fn(a : Int) -> Int { m.replace(a) })" ;;
    relock_inner) CALL="let _ = m.with_lock(fn(_a : Int) -> Int { let _ = m.lock(); 0 })" ;;
  esac
  cat > "$TMP_DIR/$CASE.pion" <<EOF
pub fn main() -> Int {
  let m : Mutex[Int] = Mutex::new(1)
  $CALL
  0
}
EOF
  PION_CACHE_DIR="$CAS_DIR/trap" "$PIONC" build --release -o "$TMP_DIR/${CASE}_bin" "$TMP_DIR/$CASE.pion"
  TRC=0
  "$TMP_DIR/${CASE}_bin" >/dev/null 2>&1 || TRC=$?
  [ "$TRC" -ne 0 ] || { echo "FAIL: native $CASE must trap" >&2; exit 1; }
  if command -v node >/dev/null 2>&1; then
    WRC=0
    PION_CACHE_DIR="$CAS_DIR/trap_w" "$PIONC" run --target wasm32 "$TMP_DIR/$CASE.pion" >/dev/null 2>&1 || WRC=$?
    [ "$WRC" -ne 0 ] || { echo "FAIL: wasm32 $CASE must trap" >&2; exit 1; }
  fi
done

# `pionc lint`: an early return while locked is reported; the balanced form is clean.
cat > "$TMP_DIR/lint_bad.pion" <<'EOF'
pub fn first(m : Mutex[Int]) -> Int {
  let v = m.lock()
  if v == 0 {
    return 0
  }
  m.unlock()
  v
}
EOF
cat > "$TMP_DIR/lint_ok.pion" <<'EOF'
pub fn first(m : Mutex[Int]) -> Int {
  let v = m.lock()
  let x = if v == 0 { 0 } else { v + 1 }
  m.unlock(x)
  x
}
EOF
RC=0
BAD="$("$PIONC" lint --json "$TMP_DIR/lint_bad.pion")" || RC=$?
[ "$RC" -eq 1 ] || { echo "FAIL: lint_bad expected rc=1, got $RC: $BAD" >&2; exit 1; }
printf '%s' "$BAD" | grep -q '"line":4,"col":5,"code":"L_MUTEX_LOCK_UNBALANCED"' ||
  { echo "FAIL: lint_bad missing L_MUTEX_LOCK_UNBALANCED at 4:5: $BAD" >&2; exit 1; }
OK="$("$PIONC" lint --json "$TMP_DIR/lint_ok.pion")" || { echo "FAIL: lint_ok not clean: $OK" >&2; exit 1; }

# Cross-package private-field Send struct + cold/warm CAS check for bare Mutex::lock()
XP_DIR="$TMP_DIR/xp_ws"
mkdir -p "$XP_DIR/packages/model/src" "$XP_DIR/packages/app/src"
cat > "$XP_DIR/pion.toml" <<'EOF'
[workspace]
members = ["packages/model", "packages/app"]
EOF
cat > "$XP_DIR/packages/model/pion.toml" <<'EOF'
[package]
name = "model"
EOF
cat > "$XP_DIR/packages/model/src/lib.pion" <<'EOF'
struct PrivInner { n : Int }
struct PrivBad { mut xs : Array[Int] }
pub struct WrapOk { inner : PrivInner }
pub struct WrapBad { inner : PrivBad }
pub fn mk_ok() -> WrapOk { WrapOk::{ inner: PrivInner::{ n: 42 } } }
pub fn mk_bad() -> WrapBad { WrapBad::{ inner: PrivBad::{ xs: [] } } }
pub fn p1() -> Int { 1 }
pub fn p2() -> Int { 2 }
pub fn p3() -> Int { 3 }
pub fn p4() -> Int { 4 }
EOF
cat > "$XP_DIR/packages/app/pion.toml" <<'EOF'
[package]
name = "app"
[dependencies]
model = { path = "../model" }
EOF
cat > "$XP_DIR/packages/app/src/main.pion" <<'EOF'
import "model"
pub fn main() -> Int {
  let m : Mutex[model::WrapOk] = Mutex::new(model::mk_ok())
  let _ = m.lock()
  m.unlock()
  0
}
EOF
PION_CACHE_DIR="$CAS_DIR/xp" "$PIONC" check "$XP_DIR/packages/app" >/dev/null
PION_CACHE_DIR="$CAS_DIR/xp" "$PIONC" check "$XP_DIR/packages/app" >/dev/null
cat > "$XP_DIR/packages/app/src/main.pion" <<'EOF'
import "model"
pub fn main() -> Int {
  let m : Mutex[model::WrapBad] = Mutex::new(model::mk_bad())
  let _ = m.lock()
  m.unlock()
  0
}
EOF
XP_BAD_RC=0
XP_BAD_OUT="$(PION_CACHE_DIR="$CAS_DIR/xp" "$PIONC" check "$XP_DIR/packages/app" 2>&1)" || XP_BAD_RC=$?
[ "$XP_BAD_RC" -ne 0 ] && printf '%s' "$XP_BAD_OUT" | grep -q '"code":"E_NOT_SEND"' ||
  { echo "FAIL: xpkg WrapBad bare lock() expected E_NOT_SEND, got rc=$XP_BAD_RC: $XP_BAD_OUT" >&2; exit 1; }

# A callback whose return type still holds an untyped `None` (`Option[<error>]`, built as
# the boxed `$pion_none_hdr`) must be normalized to the refined niche / packed layout of
# its call site by `with_lock` / `update` / `FixedArray::makei` when the callback is not
# an inlined literal: reading it as `Option[String]` used to give `Some("")`.
cat > "$TMP_DIR/cbnone.pion" <<'EOF'
struct P {
  x : Int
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

fn ao(o : Option[Array[Int]]) -> String {
  match o {
    Some(a) => "S(" + a.length().to_string() + ")"
    None => "N"
  }
}

pub fn main(world : World) -> Int {
  let m : Mutex[Int] = Mutex::new(0)
  let n : Mutex[Int] = Mutex::new(0)
  let kept : Option[String] = None
  let kp : Option[P] = None
  let ka : Option[Array[Int]] = None
  let z : Option[Int] = None
  let mut out = ""
  let (a1, a2) = m.with_lock(fn(x) -> (Option[String], Option[Int]) {
    if kept.is_some() {
      (kept, None)
    } else {
      n.with_lock(fn(y) {
        match z {
          Some(_) => (None, Some(1))
          None => (None, None)
        }
      })
    }
  })
  out = out + so(a1) + io(a2)
  let inner = fn(y : Int) -> (Option[String], Option[Int]) {
    match z {
      Some(_) => (None, Some(1))
      None => (None, None)
    }
  }
  let (b1, b2) = if kept.is_some() { (kept, None) } else { n.with_lock(inner) }
  out = out + "," + so(b1) + io(b2)
  let (c1, c2) = m.with_lock(fn(x) {
    let cb = fn(y : Int) -> (Option[P], Option[Int]) {
      match z {
        Some(_) => (None, Some(1))
        None => (None, None)
      }
    }
    if kp.is_some() { (kp, None) } else { n.with_lock(cb) }
  })
  out = out + "," + po(c1) + io(c2)
  let inner_a = fn(y : Int) -> (Option[Array[Int]], Option[Int]) {
    match z {
      Some(_) => (None, Some(1))
      None => (None, None)
    }
  }
  let (d1, d2) = if ka.is_some() { (ka, None) } else { n.with_lock(inner_a) }
  out = out + "," + ao(d1) + io(d2)
  // `inner` captured by the outer callbacks (used to stop with an ICE).
  let (f1, f2) = m.with_lock(fn(x) {
    if kept.is_some() { (kept, None) } else { n.with_lock(inner) }
  })
  out = out + "," + so(f1) + io(f2)
  let (g1, g2) = m.with_lock(fn(x) {
    match kept {
      Some(_) => (kept, None)
      None => inner(x)
    }
  })
  out = out + "," + so(g1) + io(g2)
  let tri = fn(y : Int) -> (Option[String], Option[Int], Int) {
    match z {
      Some(_) => (None, Some(1), 1)
      None => (None, None, 2)
    }
  }
  let (e1, e2, e3) = if kept.is_some() { (kept, None, 0) } else { n.with_lock(tri) }
  out = out + "," + so(e1) + io(e2) + e3.to_string()
  let res = fn(y : Int) -> Result[Option[String], Int] {
    match z {
      Some(_) => Err(1)
      None => Ok(None)
    }
  }
  let r : Result[Option[String], Int] = if kept.is_some() { Ok(kept) } else { n.with_lock(res) }
  let rs = match r {
    Ok(o) => "O" + so(o)
    Err(e) => "E" + e.to_string()
  }
  out = out + "," + rs
  let mk = fn(i : Int) -> (Option[String], Option[Int]) {
    match z {
      Some(_) => (None, Some(i))
      None => (None, None)
    }
  }
  let fa = if kept.is_some() { FixedArray::makei(2, fn(i : Int) { (kept, None) }) } else { FixedArray::makei(2, mk) }
  out = out + "," + so(fa[0].0) + io(fa[1].1)
  let ms : Mutex[Option[String]] = Mutex::new(Some("s"))
  let clear = fn(o : Option[String]) -> Option[String] { None }
  ms.update(clear)
  out = out + "," + so(ms.with_lock(fn(o) { o }))
  io_println(world, "CB " + out)
  0
}
EOF
CB_EXPECT="CB NN,NN,NN,NN,NN,NN,NN2,ON,NN,N"
cb_check() {
  [ "$2" = "$CB_EXPECT" ] || { echo "FAIL: callback untyped None $1: $2 (want $CB_EXPECT)" >&2; exit 1; }
  echo "callback untyped None $1 -> $2"
}
cb_check dev "$(PION_CACHE_DIR="$CAS_DIR/cb" "$PIONC" run "$TMP_DIR/cbnone.pion")"
PION_CACHE_DIR="$CAS_DIR/cb" "$PIONC" build --release -o "$TMP_DIR/cbnone_rel" "$TMP_DIR/cbnone.pion"
cb_check release "$("$TMP_DIR/cbnone_rel")"
if command -v node >/dev/null 2>&1; then
  cb_check wasm32 "$(PION_CACHE_DIR="$CAS_DIR/cb_w" "$PIONC" run --target wasm32 "$TMP_DIR/cbnone.pion")"
fi

echo "[PASS] mutex_struct_update (set in with_lock + replace_with + replace + traps + dev + release + wasm32 + ASan + TSan + lint + xpkg-lock + callback untyped None)"
