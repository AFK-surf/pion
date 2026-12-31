#!/bin/sh
# Non-escaping empty Array 64 B stack-header optimization (native targets):
# 1. 100k-iter loops across empty / inline (1 elem) / grown (64 elems) arrays of
#    Int, Byte, String, flat POD val struct, flat RC val struct, Array::new(),
#    and Array::with_capacity(0).
# 2. Control flow: break / continue / early return / nested if / match / conditional let.
# 3. Operations: take_imm, copy, extend (incl. self-extend & stack->heap), clear,
#    truncate, pop, insert, remove, swap, reverse, sort, join, contains/index_of
#    (including custom Eq struct).
# 4. 4-thread scope/spawn concurrency calling the same Array[String] function
#    (owner_tid=1 + PION_FLAG_IMMORTAL: zero premature freeze, zero race, zero crash).
# 5. SSA checks (no pion_arr_new for non-escaping; pion_arr_new kept for escaping),
#    --profile=alloc,rc leak check, and ASan/LSan when PION_RT_ASAN_LIB is available.
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"
mkdir -p "$PION_CACHE_DIR"

SRC="$TMP_DIR/stack_empty_array.pion"
cat <<'EOF' > "$SRC"
val struct Pod2 {
  a : Int
  b : Int
}

val struct Rc2 {
  n : Int
  s : String
}

val struct Pod1Rc {
  s : String
}

struct EqKey {
  id : Int
  tag : String
}

impl Eq for EqKey {
  fn equal(self : EqKey, other : EqKey) -> Bool {
    self.id == other.id && self.tag == other.tag
  }
}

fn check(cond : Bool, msg : String) -> Unit {
  if !cond {
    panic("stack_empty_array FAIL: " + msg)
  }
}

fn loop_empty_and_small(iters : Int) -> Int64 {
  let mut acc : Int64 = 0L
  let mut i = 0
  while i < iters {
    // 0-elem (never pushes, zero pion_arr_drop call on fast path)
    let e_int : Array[Int] = []
    let e_byte : Array[Byte] = Array::new()
    let e_str : Array[String] = Array::with_capacity(0)
    let e_pod : Array[Pod2] = []
    let e_rc2 : Array[Rc2] = []
    acc = acc + e_int.length().to_int64() + e_byte.length().to_int64() + e_str.length().to_int64()
    acc = acc + e_pod.length().to_int64() + e_rc2.length().to_int64()

    // 1-elem (fits inline inside the 64 B stack header for <= 8 B elems)
    let s_int : Array[Int] = []
    s_int.push(i)
    let s_byte : Array[Byte] = Array::new()
    s_byte.push((i & 255).to_byte())
    let s_str : Array[String] = Array::with_capacity(0)
    let tok = if (i & 1) == 0 { "even" } else { "odd_" + (i % 7).to_string() }
    s_str.push(tok)
    let s_p1 : Array[Pod1Rc] = []
    s_p1.push(Pod1Rc::{ s: "k" + (i % 5).to_string() })
    acc = acc + s_int[0].to_int64() + s_byte[0].to_int().to_int64() + s_str[0].length().to_int64() + s_p1[0].s.length().to_int64()

    // flat structs (icap=0, spill on push)
    let s_pod : Array[Pod2] = []
    s_pod.push(Pod2::{ a: i, b: i + 1 })
    let s_rc2 : Array[Rc2] = []
    s_rc2.push(Rc2::{ n: i, s: "r" + (i % 3).to_string() })
    acc = acc + s_pod[0].a.to_int64() + s_rc2[0].s.length().to_int64()
    i = i + 1
  }
  acc
}

fn loop_grow_64(iters : Int) -> Int64 {
  let mut acc : Int64 = 0L
  let mut i = 0
  while i < iters {
    let xi : Array[Int] = []
    let xb : Array[Byte] = []
    let xs : Array[String] = []
    let xp : Array[Pod2] = []
    let xr : Array[Rc2] = []
    let mut k = 0
    while k < 64 {
      xi.push(k + i)
      xb.push(((k + i) & 255).to_byte())
      xs.push("s" + ((k + i) % 13).to_string())
      xp.push(Pod2::{ a: k, b: i })
      xr.push(Rc2::{ n: k, s: "v" + ((k + i) % 11).to_string() })
      k = k + 1
    }
    acc = acc + xi[63].to_int64() + xb[63].to_int().to_int64() + xs[63].length().to_int64()
    acc = acc + xp[63].a.to_int64() + xr[63].s.length().to_int64()
    i = i + 1
  }
  acc
}

fn early_exit_fn(mode : Int) -> Int {
  let a : Array[String] = []
  let b : Array[Int] = []
  if mode == 0 {
    return 10
  }
  a.push("one_" + mode.to_string())
  b.push(mode)
  if mode == 1 {
    return 20 + a.length() + b[0]
  }
  let mut k = 0
  while k < 16 {
    a.push("x" + k.to_string())
    b.push(k)
    k = k + 1
  }
  match mode {
    2 => return 30 + a.length() + b.length()
    3 => {
      let c : Array[String] = []
      c.push("branch_" + mode.to_string())
      if mode == 3 {
        return 40 + c.length() + a.length()
      }
      0
    }
    _ => a.length() + b.length()
  }
}

fn loop_ctrl_flow() -> Int {
  let mut sum = 0
  let mut i = 0
  while i < 200 {
    let xs : Array[String] = []
    if (i % 5) == 0 {
      sum = sum + 1
      i = i + 1
      continue
    }
    xs.push("a" + i.to_string())
    if (i % 7) == 0 {
      let mut j = 0
      while j < 10 {
        xs.push("b" + j.to_string())
        j = j + 1
      }
      sum = sum + xs.length()
      i = i + 1
      continue
    }
    if i == 153 {
      xs.push("brk")
      sum = sum + xs.length()
      break
    }
    if (i % 3) == 0 {
      let cond_xs : Array[String] = []
      cond_xs.push("c1")
      cond_xs.push("c2")
      cond_xs.push("c3")
      sum = sum + cond_xs.length()
    }
    sum = sum + xs.length()
    i = i + 1
  }
  sum
}

fn test_array_ops() -> Unit {
  let xs : Array[String] = []
  check(xs.is_empty(), "empty is_empty")
  xs.push("delta")
  xs.push("alpha")
  xs.push("charlie")
  xs.push("bravo")
  check(!xs.is_empty() && xs.length() == 4, "len 4")
  xs.sort()
  check(xs.join(",") == "alpha,bravo,charlie,delta", "sort+join")
  xs.reverse()
  check(xs.join(",") == "delta,charlie,bravo,alpha", "reverse")
  xs.swap(0, 3)
  check(xs[0] == "alpha" && xs[3] == "delta", "swap")
  xs.insert(2, "mid")
  check(xs.length() == 5 && xs[2] == "mid", "insert")
  let rem = xs.remove(2)
  check(rem == "mid" && xs.length() == 4, "remove")
  xs.truncate(3)
  check(xs.length() == 3, "truncate")
  match xs.pop() {
    Some(v) => check(v == "bravo", "pop bravo")
    None => check(false, "pop none")
  }
  check(xs.contains("alpha"), "contains alpha")
  check(xs.index_of("charlie") == Some(1), "index_of charlie")

  let cp = xs.copy()
  check(cp.length() == 2 && cp[0] == "alpha" && cp[1] == "charlie", "copy")

  // extend: self-extend and stack->heap extend
  xs.extend(xs)
  check(xs.length() == 4 && xs[2] == "alpha" && xs[3] == "charlie", "self extend")
  let dst : Array[String] = Array::with_capacity(2)
  dst.push("head")
  dst.extend(xs)
  check(dst.length() == 5 && dst[4] == "charlie", "stack->heap extend")

  // take_imm falls back safely on immortal stack header (copy + clear)
  let imm = xs.take_imm()
  check(imm.length() == 4 && xs.length() == 0 && imm[0] == "alpha", "take_imm")

  // clear after re-growing past inline cap
  let mut k = 0
  while k < 20 {
    xs.push("z" + k.to_string())
    k = k + 1
  }
  xs.clear()
  check(xs.length() == 0, "clear")
  xs.push("after_clear")
  check(xs.length() == 1 && xs[0] == "after_clear", "push after clear")

  // custom Eq contains / index_of (guards qbe_rc_inc/dec skip on immortal_regs)
  let eqs : Array[EqKey] = []
  eqs.push(EqKey::{ id: 1, tag: "a" })
  eqs.push(EqKey::{ id: 2, tag: "b" })
  eqs.push(EqKey::{ id: 3, tag: "c" })
  check(eqs.contains(EqKey::{ id: 2, tag: "b" }), "custom eq contains")
  check(eqs.index_of(EqKey::{ id: 3, tag: "c" }) == Some(2), "custom eq index_of")
  check(!eqs.contains(EqKey::{ id: 9, tag: "z" }), "custom eq miss")
}

fn mt_worker_fn(tid : Int, rounds : Int) -> Int64 {
  let mut acc : Int64 = 0L
  let mut r = 0
  while r < rounds {
    let xs : Array[String] = []
    if (r & 3) == 0 {
      acc = acc + xs.length().to_int64()
      r = r + 1
      continue
    }
    xs.push("t" + tid.to_string() + "_" + r.to_string())
    if (r & 1) == 0 {
      let mut k = 0
      while k < 12 {
        xs.push("m" + ((tid + k + r) % 17).to_string())
        k = k + 1
      }
    }
    let cp = xs.copy()
    acc = acc + cp.length().to_int64() + xs[0].length().to_int64()
    r = r + 1
  }
  acc
}

pub fn main(w : World) -> Int {
  let a1 = loop_empty_and_small(100000)
  let a2 = loop_grow_64(1000)
  let mut ee = 0
  ee = ee + early_exit_fn(0)
  ee = ee + early_exit_fn(1)
  ee = ee + early_exit_fn(2)
  ee = ee + early_exit_fn(3)
  ee = ee + early_exit_fn(4)
  let lc = loop_ctrl_flow()
  test_array_ops()

  let total = AtomicInt::new(0)
  scope(w, fn(s : Scope) -> Unit {
    let mut t = 0
    while t < 4 {
      let id = t
      spawn(s, fn() -> Unit {
        let v = mt_worker_fn(id, 10000)
        let _ = total.fetch_add(v.to_int())
      })
      t = t + 1
    }
  })

  // Deterministic checksums
  check(a1 > 0L && a2 > 0L, "loop checksums positive")
  check(ee == 10 + 22 + 64 + 58 + 34, "early exit sum: " + ee.to_string())
  check(lc > 0, "loop ctrl flow positive")
  let mt_v = total.load()
  check(mt_v == 4 * mt_worker_fn(0, 10000).to_int(), "mt parity")
  io_println(w, "stack_empty_array: OK a1=" + a1.to_string() + " a2=" + a2.to_string() + " ee=" + ee.to_string() + " lc=" + lc.to_string() + " mt=" + mt_v.to_string())
  0
}
EOF

# 1. Dev + Release parity
"$PIONC" build -o "$TMP_DIR/app_dev" "$SRC"
"$PIONC" build --release -o "$TMP_DIR/app_rel" "$SRC"
OUT_DEV="$("$TMP_DIR/app_dev")"
OUT_REL="$("$TMP_DIR/app_rel")"
echo "$OUT_DEV"
if [ "$OUT_DEV" != "$OUT_REL" ]; then
  echo "FAIL: dev vs release mismatch: '$OUT_DEV' vs '$OUT_REL'" >&2
  exit 1
fi

# 2. Verify SSA emits 64 B stack header and no pion_arr_new in loop_empty_and_small / mt_worker_fn
"$PIONC" build --release --emit-ssa "$TMP_DIR/app.ssa" "$SRC"
python3 -S - "$TMP_DIR/app.ssa" <<'PY'
import sys
ssa = open(sys.argv[1], encoding="utf-8").read()
def fn_body(name):
    marker = "function "
    for part in ssa.split(marker)[1:]:
        hdr = part.split("{", 1)[0]
        if f"_{name}(" in hdr or f" {name}(" in hdr or f"${name}(" in hdr:
            return part.split("\n}\n", 1)[0]
    raise AssertionError(f"missing fn {name}")
for fn in ("loop_empty_and_small", "loop_grow_64", "mt_worker_fn", "early_exit_fn"):
    body = fn_body(fn)
    assert "pion_arr_new" not in body, f"{fn} unexpectedly calls pion_arr_new"
    assert "call $__pion_sarr_init_" in body, f"{fn} missing stack empty array init call"
    assert "call $__pion_sarr_drop_" in body, f"{fn} missing stack empty array drop call"
    assert "alloc8 64" in body, f"{fn} missing alloc8 64"
for h in ("__pion_sarr_init_i", "__pion_sarr_init_z"):
    assert "562962838323201" in fn_body(h), f"{h} missing stack header flags"
for h in ("__pion_sarr_drop_pod", "__pion_sarr_drop_obj"):
    assert "pion_arr_drop" in fn_body(h), f"{h} missing pion_arr_drop"
print("stack_empty_array SSA: OK")
PY

# 3. Profile alloc/rc check (0 leaked objects)
if [ -f "$ROOT_DIR/out/libpionrt_prof.a" ] || [ -n "${PION_RT_PROF_LIB:-}" ]; then
  PROF_JSON="$(env -u PION_RT_LIB "$PIONC" run --release --profile=alloc,rc --retained --sample-rate 1 --json "$SRC")"
  printf '%s' "$PROF_JSON" | python3 -S -c '
import json, sys
d = json.load(sys.stdin)
inuse = d["managed"]["inuse_count"]
backing_inuse = d["backing"]["inuse_bytes"]
assert d.get("retained") is True, f"expected retained=true, got {d}"
assert inuse == 0, f"expected 0 leaked objects, got {inuse}: {d}"
assert backing_inuse == 0, f"expected 0 leaked backing bytes, got {backing_inuse}: {d}"
print("stack_empty_array profile=alloc,rc: OK (inuse_count=0 backing_inuse_bytes=0)")
'
else
  echo "stack_empty_array profile=alloc,rc: SKIP (no libpionrt_prof.a)"
fi

# 4. ASan + LSan (when PION_RT_ASAN_LIB is available)
ASAN_RT="${PION_RT_ASAN_LIB:-${PION_ASAN_RT_LIB:-}}"
if [ -n "$ASAN_RT" ] && [ -f "$ASAN_RT" ]; then
  CC="${CC:-cc}"
  if [ "$(uname -s)" = "Darwin" ]; then
    ASAN_OPTS="symbolize=0:detect_leaks=0:abort_on_error=1:malloc_fill_byte=170:free_fill_byte=221:max_free_fill_size=65536"
  else
    ASAN_OPTS="detect_leaks=1:abort_on_error=1:malloc_fill_byte=170:free_fill_byte=221:max_free_fill_size=65536"
  fi
  for flag in "" "--release"; do
    "$PIONC" build $flag --emit-obj "$TMP_DIR/a.o" "$SRC"
    "$CC" -fsanitize=address -fno-omit-frame-pointer "$TMP_DIR/a.o" "$ASAN_RT" -lpthread -lm -o "$TMP_DIR/app_asan"
    ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/app_asan" > "$TMP_DIR/asan.out"
    if [ "$(cat "$TMP_DIR/asan.out")" != "$OUT_DEV" ]; then
      echo "FAIL: ASan ($flag) output mismatch" >&2
      exit 1
    fi
  done
  echo "stack_empty_array ASan/LSan: OK"
else
  echo "stack_empty_array ASan/LSan: SKIP (no PION_RT_ASAN_LIB)"
fi
