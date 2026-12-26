#!/bin/sh
set -eu
. "$(dirname -- "$0")/../lib.sh"

PIONC="${1:?usage: run_e2e.sh <pionc>}"
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

CAS_DIR="$TMP_DIR/cas"
mkdir -p "$CAS_DIR"
export PION_CACHE_DIR="$CAS_DIR"

array_cases() {
# =====================================================================
# Part 1: Core ImmArray semantics (Native + Wasm32 parity)
# =====================================================================
wf > "$TMP_DIR/j3_core.pion" <<'EOF'
#derive(Eq)
val struct FlatPod {
  x : Int
  y : Int
}

#derive(Eq)
val struct MixedRc {
  label : String
  n : Int
}

#derive(Eq)
struct Box[T] {
  a : T
}

#derive(Eq)
struct Box_i {
  a : Int
  b : Int
}

struct Boxed[T] {
  items : ImmArray[T]
}

fn id_imm[T](xs : ImmArray[T]) -> ImmArray[T] {
  xs
}

fn same_imm[T](a : ImmArray[T], b : ImmArray[T]) -> Bool {
  a == b
}

fn take_imm(xs : ImmArray[Int]) -> Int {
  let mut s = 0
  for i, v in xs {
    s = s + (i + 1) * v
  }
  s
}

fn ret_imm_lit() -> ImmArray[String] {
  ["alpha", "beta", "gamma"]
}

fn dynamic_word(i : Int) -> String {
  let words : ImmArray[String] = ["prefix" + i.to_string(), "fallback"]
  words[i & 1]
}

fn flat_words() -> Array[(Int, String)] {
  [
    (-2147483648, "a"), (1, "b"), (2, "c"), (3, "d"), (4, "e"), (5, "f"),
    (6, "g"), (7, "h"), (8, "i"), (9, "j"), (10, "k"), (11, "l"),
    (12, "m"), (13, "n"), (14, "o"), (15, "p"), (16, "q"), (17, "r"),
    (18, "s"), (19, "t"), (20, "u"), (21, "v"), (22, "w"), (23, "x"),
  ]
}

pub fn main(w : World) -> Int {
  // Both copies start with immortal strings. Overwrite one twice to exercise
  // the old slot decrement and the final array drop with heap strings.
  let rows = flat_words()
  let untouched = flat_words()
  if rows[0].0 != -2147483648 || rows[23].1 != "x" { return 2 }
  for j in 0..<2 {
    rows[0] = (j, "heap-" + j.to_string())
  }
  if rows[0].1 != "heap-1" || untouched[0].1 != "a" { return 3 }
  let limits : ImmArray[(Int64, Double)] = [(-9223372036854775808L, -1.25), (9223372036854775807L, -0.0)]
  if limits[0].0 != -9223372036854775808L || limits[0].1 != -1.25 ||
    limits[1].0 != 9223372036854775807L || limits[1].1.to_bits() != -9223372036854775808L {
    return 4
  }
  // The returned element outlives the heap table.
  for i in 0..<512 {
    let word = dynamic_word(i)
    if word != (if (i & 1) == 0 { "prefix" + i.to_string() } else { "fallback" }) {
      return 1
    }
  }
  // 1. Empty ImmArray
  let e1 : ImmArray[Int] = ImmArray::new()
  let e2 : ImmArray[Int] = []
  debug_assert(e1.is_empty(), "e1 empty")
  debug_assert(e1.length() == 0, "e1 len")
  debug_assert(e1 == e2, "empty eq")

  // 2. Literal expected-type inference (let, param, struct field, return)
  let xs : ImmArray[Int] = [10, 20, 30]
  debug_assert(!xs.is_empty(), "xs non-empty")
  debug_assert(xs.length() == 3, "xs len")
  debug_assert(xs[0] == 10 && xs[1] == 20 && xs[2] == 30, "xs idx")
  debug_assert(take_imm([2, 3, 4]) == 2 + 6 + 12, "param lit")
  let bx = Boxed::{ items: [7, 8] }
  debug_assert(bx.items.length() == 2 && bx.items[1] == 8, "field lit")
  let rs = ret_imm_lit()
  debug_assert(rs.length() == 3 && rs[2] == "gamma", "ret lit")

  // 3. Zero mutable aliasing: Array -> ImmArray -> Array
  let mut src : Array[Int] = [1, 2, 3]
  let ia1 = ImmArray::from_array(src)
  let ia2 = src.to_imm()
  src[0] = 999
  src.push(4)
  debug_assert(ia1.length() == 3 && ia1[0] == 1 && ia1[2] == 3, "from_array isolated")
  debug_assert(ia2.length() == 3 && ia2[0] == 1 && ia2[2] == 3, "to_imm isolated")
  debug_assert(ia1 == ia2, "ia1 == ia2")

  let mut mut_copy = ia1.to_array()
  mut_copy[1] = 888
  mut_copy.push(555)
  debug_assert(ia1.length() == 3 && ia1[1] == 2, "to_array isolated")

  let cp = ia1.copy()
  debug_assert(cp == ia1 && !(cp != ia1), "copy eq")

  // 4. ImmArray::make (scalars, strings, flat POD, mixed RC)
  let mk_i = ImmArray::make(4, 42)
  debug_assert(mk_i.length() == 4 && mk_i[0] == 42 && mk_i[3] == 42, "make int")
  let mk_s = ImmArray::make(3, "ok")
  debug_assert(mk_s == ["ok", "ok", "ok"], "make str eq")
  debug_assert(mk_s != ["ok", "no", "ok"], "make str ne")

  // 5. Compact 1-byte & 4-byte & 8-byte & Float/Double NaN equality
  let bs : ImmArray[Byte] = [b'a', b'b', b'c']
  let bs2 : ImmArray[Byte] = [b'a', b'b', b'c']
  let bs3 : ImmArray[Byte] = [b'a', b'b', b'd']
  debug_assert(bs == bs2 && bs != bs3, "byte eq")

  let fls : ImmArray[Double] = [1.5, 2.5]
  let fls2 : ImmArray[Double] = [1.5, 2.5]
  debug_assert(fls == fls2, "double eq")
  let pz : ImmArray[Double] = [0.0]
  let nz : ImmArray[Double] = [-0.0]
  debug_assert(pz == nz && !(pz != nz), "double +0.0 == -0.0")
  let nan = 0.0 / 0.0
  let nans : ImmArray[Double] = [nan]
  debug_assert(!(nans == nans) && nans != nans, "double NaN ne")

  // 5b. No symbol collision between ImmArray[Box[Int]] and ImmArray[Box_i]
  let bx1 : ImmArray[Box[Int]] = [Box::{ a: 1 }]
  let bx2 : ImmArray[Box[Int]] = [Box::{ a: 1 }]
  let bi1 : ImmArray[Box_i] = [Box_i::{ a: 1, b: 10 }]
  let bi2 : ImmArray[Box_i] = [Box_i::{ a: 1, b: 20 }]
  debug_assert(bx1 == bx2, "Box[Int] eq")
  debug_assert(bi1 != bi2 && !(bi1 == bi2), "Box_i ne on field b")

  // 6. Flat POD struct & Mixed RC struct ImmArray
  let mut pods_src : Array[FlatPod] = [FlatPod::{ x: 1, y: 2 }, FlatPod::{ x: 3, y: 4 }]
  let pods = pods_src.to_imm()
  pods_src[0] = FlatPod::{ x: 9, y: 9 }
  debug_assert(pods[0].x == 1 && pods[1].y == 4, "flat pod isolated")
  let pods2 : ImmArray[FlatPod] = [FlatPod::{ x: 1, y: 2 }, FlatPod::{ x: 3, y: 4 }]
  debug_assert(pods == pods2, "flat pod eq")

  let s_a = "hel" + "lo"
  let s_b = "wor" + "ld"
  let mut rcs_src : Array[MixedRc] = [
    MixedRc::{ label: s_a, n: 10 },
    MixedRc::{ label: s_b, n: 20 },
  ]
  let rcs = ImmArray::from_array(rcs_src)
  rcs_src[0] = MixedRc::{ label: "mutated", n: 99 }
  debug_assert(rcs[0].label == "hello" && rcs[0].n == 10, "mixed rc isolated")
  debug_assert(rcs[1].label == "world" && rcs[1].n == 20, "mixed rc elem1")
  let rcs2 : ImmArray[MixedRc] = [
    MixedRc::{ label: "hello", n: 10 },
    MixedRc::{ label: "world", n: 20 },
  ]
  debug_assert(rcs == rcs2, "mixed rc eq")
  let rcs_back = rcs.to_array()
  rcs_back[1] = MixedRc::{ label: "changed", n: 0 }
  debug_assert(rcs[1].label == "world", "mixed rc to_array isolated")

  // 7. Nested ImmArray & generic equality
  let mat1 : ImmArray[ImmArray[String]] = [["a", "b"], ["c"]]
  let mat2 : ImmArray[ImmArray[String]] = [["a", "b"], ["c"]]
  let mat3 : ImmArray[ImmArray[String]] = [["a", "b"], ["d"]]
  debug_assert(mat1 == mat2 && mat1 != mat3, "nested imm eq")
  debug_assert(same_imm(id_imm(xs), [10, 20, 30]), "generic imm eq")
  debug_assert(same_imm(rs, ["alpha", "beta", "gamma"]), "generic str imm eq")

  // 8. Issue #500 Phase 1: FixedArray::to_imm & Array::take_imm (Native + Wasm32 parity)
  let fa_b : FixedArray[Byte] = FixedArray::make(4, b'\x05')
  fa_b[2] = b'\x7f'
  let fi_b : ImmArray[Byte] = fa_b.to_imm()
  fa_b[0] = b'\xff'
  debug_assert(fi_b.length() == 4 && fi_b[0] == b'\x05' && fi_b[2] == b'\x7f', "FixedArray::to_imm isolated")

  let tk_i : Array[Int] = [100, 200, 300]
  let ti_i : ImmArray[Int] = tk_i.take_imm()
  debug_assert(tk_i.length() == 0 && tk_i.is_empty(), "Array::take_imm clears receiver")
  debug_assert(ti_i == [100, 200, 300], "Array::take_imm preserves ints")
  tk_i.push(777)
  debug_assert(tk_i.length() == 1 && tk_i[0] == 777 && ti_i[0] == 100, "Array::take_imm reuse isolated")

  // Aliased Array::take_imm falls back to copy + clear cleanly
  let tk_a : Array[String] = ["one" + "!", "two" + "!"]
  let tk_alias = tk_a
  let ti_a = tk_a.take_imm()
  debug_assert(tk_a.length() == 0 && tk_alias.length() == 0, "aliased take_imm clears shared receiver")
  debug_assert(ti_a == ["one!", "two!"], "aliased take_imm preserves strings")

  // Flat MixedRc struct Array::take_imm conserves element RC
  let tk_rc : Array[MixedRc] = [
    MixedRc::{ label: "k" + "1", n: 1 },
    MixedRc::{ label: "k" + "2", n: 2 },
  ]
  let ti_rc = tk_rc.take_imm()
  debug_assert(tk_rc.length() == 0 && ti_rc.length() == 2 && ti_rc[1].label == "k2", "mixed rc take_imm")

  io_println(w, "J3_CORE_OK")
  0
}
EOF

for opt in --dev --release; do
  CORE_NAT="$("$PIONC" run "$opt" "$TMP_DIR/j3_core.pion")"
  [ "$CORE_NAT" = "J3_CORE_OK" ] || { echo "FAIL: native core $opt: $CORE_NAT" >&2; exit 1; }
  echo "PASS: J3 core (Native $opt)"
  if command -v node >/dev/null 2>&1; then
    CORE_WASM="$("$PIONC" run "$opt" --target wasm32 "$TMP_DIR/j3_core.pion")"
    [ "$CORE_WASM" = "J3_CORE_OK" ] || { echo "FAIL: wasm32 core $opt: $CORE_WASM" >&2; exit 1; }
    echo "PASS: J3 core (Wasm32 $opt)"
  fi
done

# =====================================================================
# Part 2: Out-of-bounds panic checks (build exit 0 + exact bounds msg)
# =====================================================================
wf > "$TMP_DIR/j3_oob_pos.pion" <<'EOF'
pub fn main() -> Int {
  let xs : ImmArray[Int] = [1, 2, 3]
  xs[5]
}
EOF
wf > "$TMP_DIR/j3_oob_neg.pion" <<'EOF'
pub fn main() -> Int {
  let xs : ImmArray[Int] = [1, 2, 3]
  xs[-1]
}
EOF
wf > "$TMP_DIR/j3_oob_empty.pion" <<'EOF'
pub fn main() -> Int {
  let xs : ImmArray[Int] = ImmArray::new()
  xs[0]
}
EOF
check_oob_case() {
  OOB_NAME="$1"
  EXP_NAT="$2"
  EXP_WASM="$3"
  "$PIONC" build -o "$TMP_DIR/${OOB_NAME}_bin" "$TMP_DIR/${OOB_NAME}.pion"
  set +e
  OOB_ERR="$("$TMP_DIR/${OOB_NAME}_bin" 2>&1)"
  OOB_RC=$?
  set -e
  [ "$OOB_RC" -ne 0 ] || { echo "FAIL: Native ${OOB_NAME} did not panic" >&2; exit 1; }
  echo "$OOB_ERR" | grep -Fq "$EXP_NAT" || { echo "FAIL: Native ${OOB_NAME} missing '$EXP_NAT', got: $OOB_ERR" >&2; exit 1; }
  echo "PASS: J3 Native ${OOB_NAME} panic (rc=$OOB_RC, $EXP_NAT)"
  if command -v node >/dev/null 2>&1; then
    "$PIONC" build --target wasm32 -o "$TMP_DIR/${OOB_NAME}.wasm" "$TMP_DIR/${OOB_NAME}.pion"
    set +e
    W_ERR="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/${OOB_NAME}.wasm" 2>&1)"
    W_RC=$?
    set -e
    [ "$W_RC" -ne 0 ] || { echo "FAIL: Wasm32 ${OOB_NAME} did not panic" >&2; exit 1; }
    echo "$W_ERR" | grep -Fq "$EXP_WASM" || { echo "FAIL: Wasm32 ${OOB_NAME} missing '$EXP_WASM', got: $W_ERR" >&2; exit 1; }
    echo "PASS: J3 Wasm32 ${OOB_NAME} panic (rc=$W_RC, $EXP_WASM)"
  fi
}
check_oob_case j3_oob_pos "pion panic: index 5 out of bounds (len 3)" "pion panic: index out of bounds: idx=5, len=3"
check_oob_case j3_oob_neg "pion panic: index -1 out of bounds (len 3)" "pion panic: index out of bounds: idx=-1, len=3"
check_oob_case j3_oob_empty "pion panic: index 0 out of bounds (len 0)" "pion panic: index out of bounds: idx=0, len=0"

# =====================================================================
# Part 2b: CLI check/build arity rejection (never crash backend)
# =====================================================================
for AR_CASE in \
  'pub fn main() -> Int { let _ = ImmArray::make(1); 0 }' \
  'pub fn main() -> Int { let _ = ImmArray::from_array(); 0 }' \
  'pub fn main() -> Int { let a : Array[Int] = [1]; let _ = a.to_imm(1); 0 }' \
  'pub fn main() -> Int { let a : Array[Int] = [1]; let _ = a.take_imm(1); 0 }' \
  'pub fn main() -> Int { let fa = FixedArray::make(2, 1); let _ = fa.to_imm(1); 0 }' \
  'pub fn main() -> Int { let xs : ImmArray[Int] = [1]; xs.length(1) }' \
  'pub fn main(xs : ImmArray[Int, Bool]) -> Int { 0 }'
do
  printf '%s\n' "$AR_CASE" > "$TMP_DIR/j3_arity.pion"
  set +e
  CHK_OUT="$("$PIONC" check --json "$TMP_DIR/j3_arity.pion" 2>&1)"
  CHK_RC=$?
  BLD_OUT="$("$PIONC" build -o "$TMP_DIR/j3_arity_bin" "$TMP_DIR/j3_arity.pion" 2>&1)"
  BLD_RC=$?
  set -e
  [ "$CHK_RC" -ne 0 ] || { echo "FAIL: check accepted bad arity: $AR_CASE" >&2; exit 1; }
  echo "$CHK_OUT" | grep -q '"code":"E_ARITY_MISMATCH"' || { echo "FAIL: missing E_ARITY_MISMATCH: $CHK_OUT" >&2; exit 1; }
  [ "$BLD_RC" -ne 0 ] || { echo "FAIL: build accepted bad arity: $AR_CASE" >&2; exit 1; }
  [ "$BLD_RC" -lt 128 ] || { echo "FAIL: build crashed (rc=$BLD_RC): $BLD_OUT" >&2; exit 1; }
done
echo "PASS: J3 CLI arity guards (check --json + build, no crash)"

# =====================================================================
# Part 3: Multithreaded Send + Deep-Freeze + Repeated/Aliased Leaf RC
# =====================================================================
wf > "$TMP_DIR/j3_mt.pion" <<'EOF'
val struct MixedLeaf {
  tag : String
  val_n : Int
}

val struct Packet {
  id : Int
  words : ImmArray[String]
  leaves : ImmArray[MixedLeaf]
}

pub fn main(w : World) -> Int {
  // Dynamic heap strings with external aliases AND repeated occurrences inside ImmArray
  let shared_a = "leaf_" + "alpha"
  let shared_b = "leaf_" + "beta"
  let mut tmp_words : Array[String] = []
  let mut i = 0
  while i < 16 {
    tmp_words.push(if i % 2 == 0 { shared_a } else { shared_b })
    i = i + 1
  }
  let words = tmp_words.to_imm()
  // Mutate original array after freezing snapshot
  tmp_words[0] = "corrupted"
  tmp_words.push("extra")

  let leaves : ImmArray[MixedLeaf] = [
    MixedLeaf::{ tag: shared_a, val_n: 10 },
    MixedLeaf::{ tag: shared_b, val_n: 20 },
    MixedLeaf::{ tag: shared_a, val_n: 30 },
  ]
  let pkt = Packet::{ id: 7, words: words, leaves: leaves }
  let ch : Channel[Packet] = Channel::new(8)
  let m : Mutex[ImmArray[String]] = Mutex::new(words)
  let mb : Mutex[Bytes] = Mutex::new(Bytes::new(16))
  let tk_mt : Array[Int] = [1, 2, 3, 4]
  let taken_mt : ImmArray[Int] = tk_mt.take_imm()
  debug_assert(tk_mt.length() == 0 && taken_mt.length() == 4, "mt take_imm")
  let acc = AtomicInt::new(0)
  let labels : ImmArray[(String, Int)] = [("zero", 0), ("one", 1)]

  scope(w, fn(s : Scope) -> Unit {
    let mut t = 0
    while t < 4 {
      let tid = t
      spawn(s, fn() -> Unit {
        let label = labels[tid & 1]
        if label.1 != (tid & 1) || label.0 != (if tid % 2 == 0 { "zero" } else { "one" }) {
          panic("shared flat table")
        }
        let _ = mb.with_lock(fn(b : Bytes) -> Int {
          b[tid] = (tid + 10).to_byte()
          b.length()
        })
        // Exercise MT (`g_pion_mt != 0` / `pion_tls_raw()->tid`) O(1) take_imm steal on worker threads.
        let mut mt_tk_sum = 0
        let mut mr = 0
        while mr < 50 {
          let local_a : Array[Int] = [tid + 1, mr, tid + mr]
          let local_imm = local_a.take_imm()
          debug_assert(local_a.length() == 0 && local_imm.length() == 3, "worker take_imm")
          mt_tk_sum = mt_tk_sum + local_imm[0] + local_imm[2] - local_imm[0] - local_imm[2]
          mr = mr + 1
        }
        let mut local_sum = mt_tk_sum
        let mut round = 0
        while round < 50 {
          let mut j = 0
          while j < pkt.words.length() {
            local_sum = local_sum + pkt.words[j].length()
            j = j + 1
          }
          let mut k = 0
          while k < pkt.leaves.length() {
            local_sum = local_sum + pkt.leaves[k].val_n + pkt.leaves[k].tag.length()
            k = k + 1
          }
          let mlen = m.with_lock(fn(xs : ImmArray[String]) -> Int { xs.length() })
          local_sum = local_sum + mlen
          round = round + 1
        }
        let _ = acc.fetch_add(local_sum + taken_mt[tid] - taken_mt[tid])
        if tid == 0 {
          ch.send(pkt)
        }
      })
      t = t + 1
    }
  })

  let mb_sum = mb.with_lock(fn(b : Bytes) -> Int {
    b[0].to_int() + b[1].to_int() + b[2].to_int() + b[3].to_int()
  })
  debug_assert(mb_sum == 46, "Mutex[Bytes] concurrent writes")

  let got = match ch.recv() {
    Some(p) => p
    None => Packet::{ id: 0, words: [], leaves: [] }
  }
  debug_assert(got.id == 7, "pkt id")
  debug_assert(got.words.length() == 16 && got.words[0] == "leaf_alpha", "pkt words intact")
  debug_assert(got.leaves.length() == 3 && got.leaves[1].tag == "leaf_beta", "pkt leaves intact")
  // External aliases still valid after workers released their copies
  debug_assert(shared_a == "leaf_alpha" && shared_b == "leaf_beta", "external aliases intact")
  // Expected per round: words (8*10 + 8*9 = 152) + leaves (10+10 + 20+9 + 30+10 = 89) + mlen (16) = 257
  // 4 threads * 50 rounds * 257 = 51400
  let total = acc.load()
  debug_assert(total == 51400, "mt total mismatch")
  io_println(w, "J3_MT_OK:" + total.to_string())
  0
}
EOF

MT_OUT="$("$PIONC" run "$TMP_DIR/j3_mt.pion")"
[ "$MT_OUT" = "J3_MT_OK:51400" ] || { echo "FAIL: mt test: $MT_OUT" >&2; exit 1; }
echo "PASS: J3 multithreaded deep-freeze & RC ($MT_OUT)"

# Optional ASan/LSan verification of j3_core and j3_mt when compiler supports it
ASAN_CC="${CC:-cc}"
printf 'int main(void){return 0;}\n' > "$TMP_DIR/asan_probe.c"
if "$ASAN_CC" -fsanitize=address "$TMP_DIR/asan_probe.c" -o "$TMP_DIR/asan_probe" >/dev/null 2>&1 && "$TMP_DIR/asan_probe" >/dev/null 2>&1; then
  CC="$ASAN_CC" sh "$ROOT_DIR/scripts/san-rt.sh" address "$TMP_DIR/libpionrt_asan.a"
  for opt in '' '--release'; do
    T=$(mktemp -d "$TMP_DIR/rc.XXXXXX")
    "$PIONC" build $opt --emit-obj "$T/out_core.o" "$TMP_DIR/j3_core.pion"
    "$ASAN_CC" -fsanitize=address "$T/out_core.o" "$TMP_DIR/libpionrt_asan.a" -lm -lpthread -o "$T/out_core_asan"
    ASAN_CORE="$("$T/out_core_asan")"
    [ "$ASAN_CORE" = "J3_CORE_OK" ] || { echo "FAIL: ASan core: $ASAN_CORE" >&2; exit 1; }
  done
  "$PIONC" build --emit-obj "$TMP_DIR/j3_mt.o" "$TMP_DIR/j3_mt.pion"
  "$ASAN_CC" -fsanitize=address "$TMP_DIR/j3_mt.o" "$TMP_DIR/libpionrt_asan.a" -lm -lpthread -o "$TMP_DIR/j3_mt_asan"
  ASAN_MT="$("$TMP_DIR/j3_mt_asan")"
  [ "$ASAN_MT" = "J3_MT_OK:51400" ] || { echo "FAIL: ASan mt: $ASAN_MT" >&2; exit 1; }
  echo "PASS: J3 ASan/LSan (core + multithreaded 0 leaks)"
fi

}

package_cases() {
# =====================================================================
# Part 4: Cross-package .pionsig / .pionstub round-trip (Native + Wasm32)
# =====================================================================
mkdir -p "$TMP_DIR/ws/lib/src" "$TMP_DIR/ws/app/src"
wf > "$TMP_DIR/ws/lib/pion.toml" <<'EOF'
[package]
name = "lib"
version = "0.1.0"
EOF
wf > "$TMP_DIR/ws/lib/src/lib.pion" <<'EOF'
#derive(Eq)
pub val struct Config {
  tags : ImmArray[String]
}

pub fn make_config(a : Array[String]) -> Config {
  Config::{ tags: a.to_imm() }
}

pub fn wrap_one[T](x : T) -> ImmArray[T] {
  ImmArray::make(2, x)
}
EOF
wf > "$TMP_DIR/ws/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
lib = { path = "../lib" }
EOF
wf > "$TMP_DIR/ws/app/src/main.pion" <<'EOF'
import "lib"

pub fn main(w : World) -> Int {
  let mut raw : Array[String] = ["x", "y"]
  let cfg = lib::make_config(raw)
  raw.push("z")
  let wrapped = lib::wrap_one(42)
  let ok = cfg.tags == ["x", "y"] && wrapped == [42, 42]
  debug_assert(ok, "xpkg imm check")
  io_println(w, "J3_XPKG_OK")
  0
}
EOF

XPKG_NAT="$("$PIONC" run "$TMP_DIR/ws/app")"
[ "$XPKG_NAT" = "J3_XPKG_OK" ] || { echo "FAIL: xpkg native: $XPKG_NAT" >&2; exit 1; }
echo "PASS: J3 cross-package .pionstub (Native)"

if command -v node >/dev/null 2>&1; then
  XPKG_WASM="$("$PIONC" run --target wasm32 "$TMP_DIR/ws/app")"
  [ "$XPKG_WASM" = "J3_XPKG_OK" ] || { echo "FAIL: xpkg wasm32: $XPKG_WASM" >&2; exit 1; }
  echo "PASS: J3 cross-package .pionstub (Wasm32)"
fi

# Same-unit static headers, a sibling reader and a same-named imported table.
printf 'abcd' > "$TMP_DIR/ws/lib/src/raw.bin"
wf > "$TMP_DIR/ws/lib/src/tables.pion" <<'EOF'
let ints : ImmArray[Int] = [10, 20]
let names : ImmArray[String] = ["red", "blue"]
let text : String = "é猫"
let raw : ImmBytes = include_bytes("raw.bin")
let again : ImmBytes = include_bytes("raw.bin")
pub fn at(i : Int) -> Int { ints[i] }
pub fn check_tables(i : Int) -> Bool {
  ints.length() == 2 && names[i] == "blue" &&
    text.length() == 5 && text.code_unit_at(i) == 169 &&
    raw.length() == 4 && raw[i] == b'b' && again.read_u16_le(2) == 0x6463 &&
    raw.read_u32_le(0) == 0x64636261U
}
pub fn wide(i : Int) -> Int { raw.read_u32_le(i).to_int() }
EOF
wf >> "$TMP_DIR/ws/lib/src/lib.pion" <<'EOF'
pub fn sibling(i : Int) -> Int { ints[i] + raw[i].to_int() }
EOF
wf > "$TMP_DIR/ws/app/src/main.pion" <<'EOF'
import "lib"
let ints : ImmArray[Int] = [7]
pub fn main(w : World) -> Int {
  let args = world_args(w)
  if args.length() > 1 {
    let i = args[1].to_int().unwrap_or(0)
    if args.length() == 3 { return lib::wide(i) }
    return lib::at(i)
  }
  if !lib::check_tables(1) || lib::sibling(1) != 118 || lib::at(1) != 20 || ints[0] != 7 {
    panic("wrong static table")
  }
  io_println(w, "tables ok")
  0
}
EOF
# macOS uses the output basename as the code signing identifier.
bin="$TMP_DIR/tables_bin"
for pass in cold warm; do
  PION_TRACE_CAS=1 PION_CACHE_DIR="$TMP_DIR/tables_cas" "$PIONC" build --release -o "$bin" "$TMP_DIR/ws/app" 2>"$TMP_DIR/tables_$pass.log" || {
    cat "$TMP_DIR/tables_$pass.log" >&2
    exit 1
  }
  [ "$("$bin")" = "tables ok" ] || exit 1
  if [ "$pass" = cold ]; then
    cp "$bin" "$TMP_DIR/tables_cold"
    rm -f "$bin"
  fi
done
grep -Fq '[cas] bin=app HIT' "$TMP_DIR/tables_warm.log" || { cat "$TMP_DIR/tables_warm.log" >&2; exit 1; }
if [ "$(uname -s)" = Darwin ]; then
  # ld and codesign can leave different __LINKEDIT load commands on a CAS hit.
  # Compare code and static tables, omitting the filename printed by otool.
  dump_macho_sections() {
    otool -t "$1" | sed 1d
    otool -d "$1" | sed 1d
    otool -s __TEXT __const "$1" | sed 1d
    otool -s __TEXT __cstring "$1" | sed 1d
    otool -s __DATA_CONST __const "$1" | sed 1d
  }
  dump_macho_sections "$TMP_DIR/tables_cold" > "$TMP_DIR/tables_cold.sec"
  dump_macho_sections "$bin" > "$TMP_DIR/tables_warm.sec"
  test -s "$TMP_DIR/tables_cold.sec"
  cmp "$TMP_DIR/tables_cold.sec" "$TMP_DIR/tables_warm.sec"
else
  cmp "$TMP_DIR/tables_cold" "$bin"
fi
table_oob() {
  expected="pion panic: index $2 out of bounds (len $1)"
  shift
  if msg=$("$bin" "$@" 2>&1); then echo "FAIL: expected $expected" >&2; exit 1; fi
  printf '%s\n' "$msg" | grep -Fq "$expected" || { echo "FAIL: expected $expected, got $msg" >&2; exit 1; }
}
table_oob 2 -1
table_oob 2 2
table_oob 4 -1 wide
table_oob 4 1 wide
table_oob 4 4 wide
echo "PASS: release static tables across files and packages, cold/warm CAS and bounds"

# =====================================================================
# Part 4b: Cross-package symbol disambiguation (a::B__C vs a__B::C)
# =====================================================================
mkdir -p "$TMP_DIR/xcol/a/src" "$TMP_DIR/xcol/a__B/src" "$TMP_DIR/xcol/app1/src" "$TMP_DIR/xcol/app2/src"
wf > "$TMP_DIR/xcol/a/pion.toml" <<'EOF'
[package]
name = "a"
version = "0.1.0"
EOF
wf > "$TMP_DIR/xcol/a/src/lib.pion" <<'EOF'
#derive(Eq)
pub struct B__C {
  x : Int
}
EOF
wf > "$TMP_DIR/xcol/a__B/pion.toml" <<'EOF'
[package]
name = "a__B"
version = "0.1.0"
EOF
wf > "$TMP_DIR/xcol/a__B/src/lib.pion" <<'EOF'
#derive(Eq)
pub struct C {
  x : Int
  y : Int
}
EOF
for ORD in 1 2; do
  wf > "$TMP_DIR/xcol/app${ORD}/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
a = { path = "../a" }
a__B = { path = "../a__B" }
EOF
done
wf > "$TMP_DIR/xcol/app1/src/main.pion" <<'EOF'
import "a"
import "a__B"

pub fn main(w : World) -> Int {
  let u1 : ImmArray[a::B__C] = [a::B__C::{ x: 1 }]
  let u2 : ImmArray[a::B__C] = [a::B__C::{ x: 1 }]
  let v1 : ImmArray[a__B::C] = [a__B::C::{ x: 1, y: 10 }]
  let v2 : ImmArray[a__B::C] = [a__B::C::{ x: 1, y: 20 }]
  debug_assert(u1 == u2, "a::B__C eq")
  debug_assert(v1 != v2 && !(v1 == v2), "a__B::C ne on y")
  io_println(w, "J3_XCOL1_OK")
  0
}
EOF
wf > "$TMP_DIR/xcol/app2/src/main.pion" <<'EOF'
import "a__B"
import "a"

pub fn main(w : World) -> Int {
  let v1 : ImmArray[a__B::C] = [a__B::C::{ x: 1, y: 10 }]
  let v2 : ImmArray[a__B::C] = [a__B::C::{ x: 1, y: 20 }]
  let u1 : ImmArray[a::B__C] = [a::B__C::{ x: 1 }]
  let u2 : ImmArray[a::B__C] = [a::B__C::{ x: 1 }]
  debug_assert(v1 != v2 && !(v1 == v2), "a__B::C ne on y")
  debug_assert(u1 == u2, "a::B__C eq")
  io_println(w, "J3_XCOL2_OK")
  0
}
EOF
for ORD in 1 2; do
  "$PIONC" build -o "$TMP_DIR/xcol_app${ORD}_bin" "$TMP_DIR/xcol/app${ORD}"
  XCOL_NAT="$("$TMP_DIR/xcol_app${ORD}_bin")"
  [ "$XCOL_NAT" = "J3_XCOL${ORD}_OK" ] || { echo "FAIL: xcol${ORD} native: $XCOL_NAT" >&2; exit 1; }
  "$PIONC" build --target wasm32 --emit-ssa "$TMP_DIR/xcol_app${ORD}.ssa" -o "$TMP_DIR/xcol_app${ORD}.wasm" "$TMP_DIR/xcol/app${ORD}"
  grep -Eq 'pion_eq_iarr_st_0P(1_a|13_a_u_u[0-9a-f]{8})_N6_B_u_uC_A0\(' "$TMP_DIR/xcol_app${ORD}.ssa" || { echo "FAIL: missing a::B__C eq helper in app${ORD}" >&2; grep 'pion_eq_' "$TMP_DIR/xcol_app${ORD}.ssa" >&2 || true; exit 1; }
  grep -Eq 'pion_eq_iarr_st_0P(6_a_u_uB|18_a_u_uB_u_u[0-9a-f]{8})_N1_C_A0\(' "$TMP_DIR/xcol_app${ORD}.ssa" || { echo "FAIL: missing a__B::C eq helper in app${ORD}" >&2; grep 'pion_eq_' "$TMP_DIR/xcol_app${ORD}.ssa" >&2 || true; exit 1; }
  if command -v node >/dev/null 2>&1; then
    XCOL_WASM="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/xcol_app${ORD}.wasm")"
    [ "$XCOL_WASM" = "J3_XCOL${ORD}_OK" ] || { echo "FAIL: xcol${ORD} wasm32: $XCOL_WASM" >&2; exit 1; }
  fi
done
echo "PASS: J3 cross-package a::B__C vs a__B::C disambiguation (both orders, Native + Wasm32 + SSA)"

# =====================================================================
# Part 4c: Cross-package reversible encoding (a-b::Item vs a_b::Item)
# =====================================================================
mkdir -p "$TMP_DIR/xhyp/a-b/src" "$TMP_DIR/xhyp/a_b/src" "$TMP_DIR/xhyp/app1/src" "$TMP_DIR/xhyp/app2/src"
wf > "$TMP_DIR/xhyp/a-b/pion.toml" <<'EOF'
[package]
name = "a-b"
version = "0.1.0"
EOF
wf > "$TMP_DIR/xhyp/a-b/src/lib.pion" <<'EOF'
#derive(Eq)
pub struct Item {
  x : Int
}

pub fn tag() -> Int { 11 }

#derive(Eq)
pub enum Kind {
  A
  B
}
EOF
wf > "$TMP_DIR/xhyp/a_b/pion.toml" <<'EOF'
[package]
name = "a_b"
version = "0.1.0"
EOF
wf > "$TMP_DIR/xhyp/a_b/src/lib.pion" <<'EOF'
#derive(Eq)
pub struct Item {
  x : Int
  y : Int
}

pub fn tag() -> Int { 22 }

#derive(Eq)
pub enum Kind {
  B
  A
}
EOF
for ORD in 1 2; do
  wf > "$TMP_DIR/xhyp/app${ORD}/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
a-b = { path = "../a-b" }
a_b = { path = "../a_b" }
EOF
done
wf > "$TMP_DIR/xhyp/app1/src/main.pion" <<'EOF'
import "a-b" as left
import "a_b"

fn same[T](x : T, y : T) -> Bool { x == y }
fn apply(f : () -> Int) -> Int { f() }

pub fn main(w : World) -> Int {
  let u1 : ImmArray[left::Item] = [left::Item::{ x: 1 }]
  let u2 : ImmArray[left::Item] = [left::Item::{ x: 1 }]
  let v1 : ImmArray[a_b::Item] = [a_b::Item::{ x: 1, y: 10 }]
  let v2 : ImmArray[a_b::Item] = [a_b::Item::{ x: 1, y: 20 }]
  debug_assert(same(u1, u2), "a-b::Item eq via generic same")
  debug_assert(!same(v1, v2), "a_b::Item ne on y via generic same")
  debug_assert(apply(left::tag) == 11, "a-b::tag wrapper")
  debug_assert(apply(a_b::tag) == 22, "a_b::tag wrapper")
  let lk_a = left::Kind::A
  let lk_b = left::Kind::B
  let rk_a = a_b::Kind::A
  let rk_b = a_b::Kind::B
  let l_code = match lk_a { left::Kind::A => 101; left::Kind::B => 102 }
  let r_code = match rk_a { a_b::Kind::B => 201; a_b::Kind::A => 202 }
  debug_assert(l_code == 101 && r_code == 202, "enum const hdr tags distinct")
  debug_assert(lk_a != lk_b && rk_a != rk_b, "enum variants distinct")
  io_println(w, "J3_XHYP1_OK")
  0
}
EOF
wf > "$TMP_DIR/xhyp/app2/src/main.pion" <<'EOF'
import "a_b"
import "a-b" as left

fn same[T](x : T, y : T) -> Bool { x == y }
fn apply(f : () -> Int) -> Int { f() }

pub fn main(w : World) -> Int {
  let v1 : ImmArray[a_b::Item] = [a_b::Item::{ x: 1, y: 10 }]
  let v2 : ImmArray[a_b::Item] = [a_b::Item::{ x: 1, y: 20 }]
  let u1 : ImmArray[left::Item] = [left::Item::{ x: 1 }]
  let u2 : ImmArray[left::Item] = [left::Item::{ x: 1 }]
  debug_assert(!same(v1, v2), "a_b::Item ne on y via generic same")
  debug_assert(same(u1, u2), "a-b::Item eq via generic same")
  debug_assert(apply(a_b::tag) == 22, "a_b::tag wrapper")
  debug_assert(apply(left::tag) == 11, "a-b::tag wrapper")
  let rk_a = a_b::Kind::A
  let rk_b = a_b::Kind::B
  let lk_a = left::Kind::A
  let lk_b = left::Kind::B
  let r_code = match rk_a { a_b::Kind::B => 201; a_b::Kind::A => 202 }
  let l_code = match lk_a { left::Kind::A => 101; left::Kind::B => 102 }
  debug_assert(r_code == 202 && l_code == 101, "enum const hdr tags distinct")
  debug_assert(rk_a != rk_b && lk_a != lk_b, "enum variants distinct")
  io_println(w, "J3_XHYP2_OK")
  0
}
EOF
for ORD in 1 2; do
  "$PIONC" build -o "$TMP_DIR/xhyp_app${ORD}_bin" "$TMP_DIR/xhyp/app${ORD}"
  XHYP_NAT="$("$TMP_DIR/xhyp_app${ORD}_bin")"
  [ "$XHYP_NAT" = "J3_XHYP${ORD}_OK" ] || { echo "FAIL: xhyp${ORD} native: $XHYP_NAT" >&2; exit 1; }
  "$PIONC" build --target wasm32 --emit-ssa "$TMP_DIR/xhyp_app${ORD}.ssa" -o "$TMP_DIR/xhyp_app${ORD}.wasm" "$TMP_DIR/xhyp/app${ORD}"
  grep -Eq 'pion_eq_iarr_st_0P(4_a_db|16_a_db_u_u[0-9a-f]{8})_N4_Item_A0\(' "$TMP_DIR/xhyp_app${ORD}.ssa" || { echo "FAIL: missing a-b::Item eq helper in app${ORD}" >&2; grep 'pion_eq_' "$TMP_DIR/xhyp_app${ORD}.ssa" >&2 || true; exit 1; }
  grep -Eq 'pion_eq_iarr_st_0P(4_a_ub|16_a_ub_u_u[0-9a-f]{8})_N4_Item_A0\(' "$TMP_DIR/xhyp_app${ORD}.ssa" || { echo "FAIL: missing a_b::Item eq helper in app${ORD}" >&2; grep 'pion_eq_' "$TMP_DIR/xhyp_app${ORD}.ssa" >&2 || true; exit 1; }
  grep -Eq 'call \$[[:alnum:]_]*fn_same__mono__ZQ_ZO\(l [^,]+, l [^,]+, l \$[[:alnum:]_]*pion_eq_iarr_st_0P(4_a_db|16_a_db_u_u[0-9a-f]{8})_N4_Item_A0\)' "$TMP_DIR/xhyp_app${ORD}.ssa" || { echo "FAIL: missing a-b::Item comparator in shared same call in app${ORD}" >&2; grep 'same__mono_' "$TMP_DIR/xhyp_app${ORD}.ssa" >&2 || true; exit 1; }
  grep -Eq 'call \$[[:alnum:]_]*fn_same__mono__ZQ_ZO\(l [^,]+, l [^,]+, l \$[[:alnum:]_]*pion_eq_iarr_st_0P(4_a_ub|16_a_ub_u_u[0-9a-f]{8})_N4_Item_A0\)' "$TMP_DIR/xhyp_app${ORD}.ssa" || { echo "FAIL: missing a_b::Item comparator in shared same call in app${ORD}" >&2; grep 'same__mono_' "$TMP_DIR/xhyp_app${ORD}.ssa" >&2 || true; exit 1; }
  if command -v node >/dev/null 2>&1; then
    XHYP_WASM="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/xhyp_app${ORD}.wasm")"
    [ "$XHYP_WASM" = "J3_XHYP${ORD}_OK" ] || { echo "FAIL: xhyp${ORD} wasm32: $XHYP_WASM" >&2; exit 1; }
  fi
done
echo "PASS: J3 cross-package a-b::Item vs a_b::Item reversible encoding (mono + wrap + enum hdr, both orders, Native + Wasm32 + SSA)"

# =====================================================================
# Part 4d: R6 prefix-free encoding (a_::tag vs a::_tag, 2-arg mono split, mixed enum _u_/_b_ hdr)
# =====================================================================
mkdir -p "$TMP_DIR/xr6/a_/src" "$TMP_DIR/xr6/a/src" "$TMP_DIR/xr6/p/src" "$TMP_DIR/xr6/app1/src" "$TMP_DIR/xr6/app2/src"
wf > "$TMP_DIR/xr6/a_/pion.toml" <<'EOF'
[package]
name = "a_"
version = "0.1.0"
EOF
wf > "$TMP_DIR/xr6/a_/src/lib.pion" <<'EOF'
pub fn tag() -> Int { 11 }
EOF
wf > "$TMP_DIR/xr6/a/pion.toml" <<'EOF'
[package]
name = "a"
version = "0.1.0"
EOF
wf > "$TMP_DIR/xr6/a/src/lib.pion" <<'EOF'
pub fn _tag() -> Int { 22 }
EOF
wf > "$TMP_DIR/xr6/p/pion.toml" <<'EOF'
[package]
name = "p"
version = "0.1.0"
EOF
wf > "$TMP_DIR/xr6/p/src/lib.pion" <<'EOF'
#derive(Eq)
pub struct A { pub x : Int }
#derive(Eq)
pub struct B_p__C { pub x : Int, pub y : Int }
#derive(Eq)
pub struct A_p__B { pub x : Int, pub y : Int, pub z : Int }
#derive(Eq)
pub struct C { pub x : Int }
EOF
for ORD in 1 2; do
  wf > "$TMP_DIR/xr6/app${ORD}/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
a_ = { path = "../a_" }
a = { path = "../a" }
p = { path = "../p" }
EOF
done
wf > "$TMP_DIR/xr6/app1/src/main.pion" <<'EOF'
import "a_"
import "a"
import "p"

enum E {
  Flag(Bool)
  Flag_1
  Other(Int)
}

fn apply(f : () -> Int) -> Int { f() }

fn pair_layout[X, Y](x1 : X, x2 : X, y1 : Y, y2 : Y) -> Int {
  let a = if x1 == x2 { 1 } else { 0 }
  let b = if y1 == y2 { 10 } else { 0 }
  a + b
}

fn eval_e(e : E) -> Int {
  match e {
    E::Flag(b) => if b { 101 } else { 100 }
    E::Flag_1 => 200
    E::Other(n) => 300 + n
  }
}

pub fn main(w : World) -> Int {
  debug_assert(apply(a_::tag) == 11, "a_::tag")
  debug_assert(apply(a::_tag) == 22, "a::_tag")
  let r1 = pair_layout(p::A::{ x: 1 }, p::A::{ x: 1 }, p::B_p__C::{ x: 1, y: 2 }, p::B_p__C::{ x: 1, y: 3 })
  let r2 = pair_layout(p::A_p__B::{ x: 1, y: 2, z: 3 }, p::A_p__B::{ x: 1, y: 2, z: 4 }, p::C::{ x: 5 }, p::C::{ x: 5 })
  debug_assert(r1 == 1 && r2 == 10, "pair_layout distinct mono")
  let e_t = E::Flag(true)
  let e_f = E::Flag(false)
  let e_1 = E::Flag_1
  let e_o = E::Other(7)
  debug_assert(eval_e(e_t) == 101 && eval_e(e_f) == 100 && eval_e(e_1) == 200 && eval_e(e_o) == 307, "enum u/b hdr order 1")
  io_println(w, "J3_XR6_1_OK")
  0
}
EOF
wf > "$TMP_DIR/xr6/app2/src/main.pion" <<'EOF'
import "a"
import "a_"
import "p"

enum E {
  Flag(Bool)
  Flag_1
  Other(Int)
}

fn apply(f : () -> Int) -> Int { f() }

fn pair_layout[X, Y](x1 : X, x2 : X, y1 : Y, y2 : Y) -> Int {
  let a = if x1 == x2 { 1 } else { 0 }
  let b = if y1 == y2 { 10 } else { 0 }
  a + b
}

fn eval_e(e : E) -> Int {
  match e {
    E::Flag(b) => if b { 101 } else { 100 }
    E::Flag_1 => 200
    E::Other(n) => 300 + n
  }
}

pub fn main(w : World) -> Int {
  debug_assert(apply(a::_tag) == 22, "a::_tag")
  debug_assert(apply(a_::tag) == 11, "a_::tag")
  let r2 = pair_layout(p::A_p__B::{ x: 1, y: 2, z: 3 }, p::A_p__B::{ x: 1, y: 2, z: 4 }, p::C::{ x: 5 }, p::C::{ x: 5 })
  let r1 = pair_layout(p::A::{ x: 1 }, p::A::{ x: 1 }, p::B_p__C::{ x: 1, y: 2 }, p::B_p__C::{ x: 1, y: 3 })
  debug_assert(r1 == 1 && r2 == 10, "pair_layout distinct mono")
  let e_1 = E::Flag_1
  let e_f = E::Flag(false)
  let e_t = E::Flag(true)
  let e_o = E::Other(7)
  debug_assert(eval_e(e_1) == 200 && eval_e(e_f) == 100 && eval_e(e_t) == 101 && eval_e(e_o) == 307, "enum u/b hdr order 2")
  io_println(w, "J3_XR6_2_OK")
  0
}
EOF
for ORD in 1 2; do
  "$PIONC" build -o "$TMP_DIR/xr6_app${ORD}_bin" "$TMP_DIR/xr6/app${ORD}"
  XR6_NAT="$("$TMP_DIR/xr6_app${ORD}_bin")"
  [ "$XR6_NAT" = "J3_XR6_${ORD}_OK" ] || { echo "FAIL: xr6_${ORD} native: $XR6_NAT" >&2; exit 1; }
  "$PIONC" build --target wasm32 --emit-ssa "$TMP_DIR/xr6_app${ORD}.ssa" -o "$TMP_DIR/xr6_app${ORD}.wasm" "$TMP_DIR/xr6/app${ORD}"
  grep -Eq 'wrap_ef_0P(3_a_u|15_a_u_u_u[0-9a-f]{8})_N3_tag\(' "$TMP_DIR/xr6_app${ORD}.ssa" || { echo "FAIL: missing a_::tag wrapper in xr6 app${ORD}" >&2; grep 'wrap_ef_' "$TMP_DIR/xr6_app${ORD}.ssa" >&2 || true; exit 1; }
  grep -Eq 'wrap_ef_0P(1_a|13_a_u_u[0-9a-f]{8})_N5__utag\(' "$TMP_DIR/xr6_app${ORD}.ssa" || { echo "FAIL: missing a::_tag wrapper in xr6 app${ORD}" >&2; grep 'wrap_ef_' "$TMP_DIR/xr6_app${ORD}.ssa" >&2 || true; exit 1; }
  grep -Eq 'pair_layout__mono_0L[0-9]+_(p__A|0P13_p_u_u[0-9a-f]{8}_N1_A)_0L[0-9]+_(p__B_p__C|0P13_p_u_u[0-9a-f]{8}_N[0-9]+_B_up_u_uC)\(' "$TMP_DIR/xr6_app${ORD}.ssa" || { echo "FAIL: missing (A, B_p__C) mono in xr6 app${ORD}" >&2; grep 'pair_layout__mono_' "$TMP_DIR/xr6_app${ORD}.ssa" >&2 || true; exit 1; }
  grep -Eq 'pair_layout__mono_0L[0-9]+_(p__A_p__B|0P13_p_u_u[0-9a-f]{8}_N[0-9]+_A_up_u_uB)_0L[0-9]+_(p__C|0P13_p_u_u[0-9a-f]{8}_N1_C)\(' "$TMP_DIR/xr6_app${ORD}.ssa" || { echo "FAIL: missing (A_p__B, C) mono in xr6 app${ORD}" >&2; grep 'pair_layout__mono_' "$TMP_DIR/xr6_app${ORD}.ssa" >&2 || true; exit 1; }
  grep -Fq 'pion_enum_u_E_M7_Flag_u1_hdr' "$TMP_DIR/xr6_app${ORD}.ssa" || { echo "FAIL: missing _u_ enum hdr in xr6 app${ORD}" >&2; grep 'pion_enum_' "$TMP_DIR/xr6_app${ORD}.ssa" >&2 || true; exit 1; }
  grep -Fq 'pion_enum_b_E_M4_Flag_1_hdr' "$TMP_DIR/xr6_app${ORD}.ssa" || { echo "FAIL: missing _b_ enum hdr in xr6 app${ORD}" >&2; grep 'pion_enum_' "$TMP_DIR/xr6_app${ORD}.ssa" >&2 || true; exit 1; }
  if command -v node >/dev/null 2>&1; then
    XR6_WASM="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/xr6_app${ORD}.wasm")"
    [ "$XR6_WASM" = "J3_XR6_${ORD}_OK" ] || { echo "FAIL: xr6_${ORD} wasm32: $XR6_WASM" >&2; exit 1; }
  fi
done
echo "PASS: J3 R6 prefix-free encoding (a_::tag vs a::_tag, 2-arg mono split, mixed enum _u_/_b_ hdr, both orders, Native + Wasm32 + SSA)"

# =====================================================================
# Part 4e: R7 namespace disjointness (wrap_ef vs wrap_em, T_::tag vs T::_tag, trait A_/B vs A/_B)
# =====================================================================
mkdir -p "$TMP_DIR/xr7/p/src" "$TMP_DIR/xr7/m_p/src" "$TMP_DIR/xr7/app1/src" "$TMP_DIR/xr7/app2/src"
wf > "$TMP_DIR/xr7/p/pion.toml" <<'EOF'
[package]
name = "p"
version = "0.1.0"
EOF
wf > "$TMP_DIR/xr7/p/src/lib.pion" <<'EOF'
pub struct T { pub x : Int }
pub fn T::tag() -> Int { 11 }
EOF
wf > "$TMP_DIR/xr7/m_p/pion.toml" <<'EOF'
[package]
name = "m_p"
version = "0.1.0"
EOF
wf > "$TMP_DIR/xr7/m_p/src/lib.pion" <<'EOF'
pub fn T_M3_tag() -> Int { 22 }
EOF
for ORD in 1 2; do
  wf > "$TMP_DIR/xr7/app${ORD}/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
p = { path = "../p" }
m_p = { path = "../m_p" }
EOF
done
wf > "$TMP_DIR/xr7/app1/src/main.pion" <<'EOF'
import "p"
import "m_p"

struct T_ { x : Int }
fn T_::tag() -> Int { 31 }
struct T { x : Int }
fn T::_tag() -> Int { 32 }

trait A_ { fn score(self : Self) -> Int }
trait A { fn score(self : Self) -> Int }
struct B { x : Int }
struct _B { x : Int }
impl A_ for B { fn score(self : B) -> Int { 41 + self.x } }
impl A for _B { fn score(self : _B) -> Int { 42 + self.x } }

fn apply(f : () -> Int) -> Int { f() }
fn call_a_(d : dyn A_) -> Int { d.score() }
fn call_a(d : dyn A) -> Int { d.score() }

pub fn main(w : World) -> Int {
  debug_assert(apply(p::T::tag) == 11, "wrap_em p::T::tag")
  debug_assert(apply(m_p::T_M3_tag) == 22, "wrap_ef m_p::T_M3_tag")
  debug_assert(T_::tag() == 31 && T::_tag() == 32, "direct T_::tag vs T::_tag")
  debug_assert(apply(T_::tag) == 31 && apply(T::_tag) == 32, "wrap_lm T_::tag vs T::_tag")
  let d1 : dyn A_ = B::{ x: 0 }
  let d2 : dyn A = _B::{ x: 0 }
  debug_assert(call_a_(d1) == 41 && call_a(d2) == 42, "vtable A_/B vs A/_B")
  io_println(w, "J3_XR7_1_OK")
  0
}
EOF
wf > "$TMP_DIR/xr7/app2/src/main.pion" <<'EOF'
import "m_p"
import "p"

struct T { x : Int }
fn T::_tag() -> Int { 32 }
struct T_ { x : Int }
fn T_::tag() -> Int { 31 }

trait A { fn score(self : Self) -> Int }
trait A_ { fn score(self : Self) -> Int }
struct _B { x : Int }
struct B { x : Int }
impl A for _B { fn score(self : _B) -> Int { 42 + self.x } }
impl A_ for B { fn score(self : B) -> Int { 41 + self.x } }

fn apply(f : () -> Int) -> Int { f() }
fn call_a(d : dyn A) -> Int { d.score() }
fn call_a_(d : dyn A_) -> Int { d.score() }

pub fn main(w : World) -> Int {
  debug_assert(apply(m_p::T_M3_tag) == 22, "wrap_ef m_p::T_M3_tag")
  debug_assert(apply(p::T::tag) == 11, "wrap_em p::T::tag")
  debug_assert(T::_tag() == 32 && T_::tag() == 31, "direct T::_tag vs T_::tag")
  debug_assert(apply(T::_tag) == 32 && apply(T_::tag) == 31, "wrap_lm T::_tag vs T_::tag")
  let d2 : dyn A = _B::{ x: 0 }
  let d1 : dyn A_ = B::{ x: 0 }
  debug_assert(call_a(d2) == 42 && call_a_(d1) == 41, "vtable A/_B vs A_/B")
  io_println(w, "J3_XR7_2_OK")
  0
}
EOF
for ORD in 1 2; do
  "$PIONC" build -o "$TMP_DIR/xr7_app${ORD}_bin" "$TMP_DIR/xr7/app${ORD}"
  XR7_NAT="$("$TMP_DIR/xr7_app${ORD}_bin")"
  [ "$XR7_NAT" = "J3_XR7_${ORD}_OK" ] || { echo "FAIL: xr7_${ORD} native: $XR7_NAT" >&2; exit 1; }
  "$PIONC" build --target wasm32 --emit-ssa "$TMP_DIR/xr7_app${ORD}.ssa" -o "$TMP_DIR/xr7_app${ORD}.wasm" "$TMP_DIR/xr7/app${ORD}"
  grep -Eq 'wrap_(lm|em)_(p__T|0P13_p_u_u[0-9a-f]{8}_N1_T)_M3_tag\(' "$TMP_DIR/xr7_app${ORD}.ssa" || { echo "FAIL: missing method wrapper for p::T::tag in xr7 app${ORD}" >&2; grep 'wrap_' "$TMP_DIR/xr7_app${ORD}.ssa" >&2 || true; exit 1; }
  grep -Eq 'wrap_ef_(m_p__T_M3_tag|0P16_m_up_u_u[0-9a-f]{8}_N[0-9]+_T_uM3_utag)\(' "$TMP_DIR/xr7_app${ORD}.ssa" || { echo "FAIL: missing wrap_ef in xr7 app${ORD}" >&2; grep 'wrap_' "$TMP_DIR/xr7_app${ORD}.ssa" >&2 || true; exit 1; }
  grep -Fq 'm_0P3_T_u_N3_tag(' "$TMP_DIR/xr7_app${ORD}.ssa" || { echo "FAIL: missing T_::tag method def in xr7 app${ORD}" >&2; grep '_m_' "$TMP_DIR/xr7_app${ORD}.ssa" >&2 || true; exit 1; }
  grep -Fq 'm_0P1_T_N5__utag(' "$TMP_DIR/xr7_app${ORD}.ssa" || { echo "FAIL: missing T::_tag method def in xr7 app${ORD}" >&2; grep '_m_' "$TMP_DIR/xr7_app${ORD}.ssa" >&2 || true; exit 1; }
  grep -Fq 'pion_vtable_0P3_A_u_N1_B' "$TMP_DIR/xr7_app${ORD}.ssa" || { echo "FAIL: missing vtable A_/B in xr7 app${ORD}" >&2; grep 'pion_vtable_' "$TMP_DIR/xr7_app${ORD}.ssa" >&2 || true; exit 1; }
  grep -Fq 'pion_vtable_0P1_A_N3__uB' "$TMP_DIR/xr7_app${ORD}.ssa" || { echo "FAIL: missing vtable A/_B in xr7 app${ORD}" >&2; grep 'pion_vtable_' "$TMP_DIR/xr7_app${ORD}.ssa" >&2 || true; exit 1; }
  if command -v node >/dev/null 2>&1; then
    XR7_WASM="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/xr7_app${ORD}.wasm")"
    [ "$XR7_WASM" = "J3_XR7_${ORD}_OK" ] || { echo "FAIL: xr7_${ORD} wasm32: $XR7_WASM" >&2; exit 1; }
  fi
done
echo "PASS: J3 R7 namespace disjointness (wrap_ef vs wrap_em, T_::tag vs T::_tag, vtable A_/B vs A/_B, both orders, Native + Wasm32 + SSA)"

# =====================================================================
# Part 4f: R8/R9 cross-package impl_method_sym, generic trait-bound dispatch & pkg_prefix boundary
# =====================================================================
mkdir -p "$TMP_DIR/xr8/left/src" "$TMP_DIR/xr8/right/src" "$TMP_DIR/xr8/p/src" "$TMP_DIR/xr8/p_m_A/src" "$TMP_DIR/xr8/app1/src" "$TMP_DIR/xr8/app2/src"
wf > "$TMP_DIR/xr8/left/pion.toml" <<'EOF'
[package]
name = "left"
version = "0.1.0"
EOF
wf > "$TMP_DIR/xr8/left/src/lib.pion" <<'EOF'
pub trait A {
  fn score(self : Self) -> Int
}
EOF
wf > "$TMP_DIR/xr8/right/pion.toml" <<'EOF'
[package]
name = "right"
version = "0.1.0"
EOF
wf > "$TMP_DIR/xr8/right/src/lib.pion" <<'EOF'
pub trait A {
  fn score(self : Self) -> Int
}
EOF
wf > "$TMP_DIR/xr8/p/pion.toml" <<'EOF'
[package]
name = "p"
version = "0.1.0"
EOF
wf > "$TMP_DIR/xr8/p/src/lib.pion" <<'EOF'
pub struct A_m_B { pub x : Int }
pub fn A_m_B::tag() -> Int { 11 }
struct MakeB { x : Int }
fn MakeB::length(self : MakeB) -> Int { -3 }
fn make() -> MakeB { MakeB::{ x: 0 } }
pub fn via_make_div[T](_ : T) -> Int {
  make().length() / 2
}
EOF
wf > "$TMP_DIR/xr8/p_m_A/pion.toml" <<'EOF'
[package]
name = "p_m_A"
version = "0.1.0"
EOF
wf > "$TMP_DIR/xr8/p_m_A/src/lib.pion" <<'EOF'
pub struct B { pub x : Int }
pub fn B::tag() -> Int { 22 }
EOF
for ORD in 1 2; do
  wf > "$TMP_DIR/xr8/app${ORD}/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
left = { path = "../left" }
right = { path = "../right" }
p = { path = "../p" }
p_m_A = { path = "../p_m_A" }
EOF
done
wf > "$TMP_DIR/xr8/app1/src/main.pion" <<'EOF'
import "left"
import "right"
import "p"
import "p_m_A"

struct B { x : Int }
fn B::score(self : B) -> Int { 33 + self.x }
fn B::pick(self : B) -> Option[Int] { Some(33 + self.x) }
fn B::trim(self : B) -> Int { 7 + self.x }
impl left::A for B {
  fn score(self : B) -> Int { 11 + self.x }
}
impl right::A for B {
  fn score(self : B) -> Int { 22 + self.x }
}

trait CustomLen {
  fn length(self : Self) -> Int
}
impl CustomLen for String {
  fn length(self : String) -> Int { 77 }
}

trait CustomSlice {
  fn slice(self : Self, a : Int, b : Int) -> Bytes
}
impl CustomSlice for Bytes {
  fn slice(self : Bytes, _a : Int, _b : Int) -> Bytes { "Z".to_bytes() }
}

trait CustomShow {
  fn to_string(self : Self) -> String
}
impl CustomShow for Int {
  fn to_string(self : Int) -> String { "CUSTOM_INT" }
}

trait Pick {
  fn pick(self : Self) -> Option[Int]
}
impl Pick for B {
  fn pick(self : B) -> Option[Int] { Some(11 + self.x) }
}

trait BigLen {
  fn length(self : Self) -> Int64
}
impl BigLen for String {
  fn length(self : String) -> Int64 { 4294967296L }
}

trait IntTrim {
  fn trim(self : Self) -> Int
}
impl IntTrim for String {
  fn trim(self : String) -> Int { 7 }
}

trait PassthruSlice {
  fn slice(self : Self, a : Int, b : Int) -> Bytes
}
impl PassthruSlice for Bytes {
  fn slice(self : Bytes, _a : Int, _b : Int) -> Bytes { self }
}

trait NegLen {
  fn length(self : Self) -> Int
}
impl NegLen for String {
  fn length(self : String) -> Int { -3 }
}

struct Holder { mut n : Int }
trait BumpMin {
  fn min(self : Self, h : Holder) -> Int
}
impl BumpMin for Int {
  fn min(self : Int, h : Holder) -> Int {
    h.n = h.n + 1
    self
  }
}

fn make() -> String { "hi" }

fn call_left(d : dyn left::A) -> Int { d.score() }
fn call_right(d : dyn right::A) -> Int { d.score() }
fn via_left[T : left::A](x : T) -> Int { x.score() }
fn via_right[T : right::A](x : T) -> Int { x.score() }
fn via_len[T : CustomLen](s : T) -> Int { s.length() }
fn via_slice_str[T : CustomSlice](x : T) -> String { x.slice(0, 1).to_string() }
fn via_sb_show[T : CustomShow](x : T) -> String {
  let sb = StringBuilder()
  sb.write_string(x.to_string())
  sb.to_string()
}
fn via_pick[T : Pick](x : T) -> Int {
  match x.pick() {
    Some(v) => v
    None => -1
  }
}
fn via_sb_biglen[T : BigLen](x : T) -> String {
  let sb = StringBuilder()
  sb.write_string(x.length().to_string())
  sb.to_string()
}
fn via_trim_add[T : IntTrim](x : T) -> Int {
  x.trim() + 1 + 2
}
fn via_ro_slice[T : PassthruSlice](x : T) -> Bytes {
  let b = x.slice(0, 1)
  b[0] = 65 as Byte
  b
}
fn via_neg_len_div[T : NegLen](x : T) -> Int {
  let a = x.length() / 2
  let n = x.length()
  let b = n / 2
  a * 10 + b
}
fn via_trait_min[T : BumpMin](x : T, h : Holder) -> Int {
  let mut i = 0
  let mut acc = 0
  while i < 2 {
    let _ = x.min(h)
    acc = acc + h.n
    i = i + 1
  }
  acc
}

pub fn main(w : World) -> Int {
  let d1 : dyn left::A = B::{ x: 0 }
  let d2 : dyn right::A = B::{ x: 0 }
  let inh_pick = match (B::{ x: 0 }).pick() {
    Some(v) => v
    None => -1
  }
  let mb = via_ro_slice("xy".to_bytes())
  let inh_trim = B::{ x: 0 }.trim() + 1 + 2
  let res = "J3_XR8_1:" +
    B::{ x: 0 }.score().to_string() + "," +
    call_left(d1).to_string() + "," +
    call_right(d2).to_string() + "," +
    via_left(B::{ x: 0 }).to_string() + "," +
    via_right(B::{ x: 0 }).to_string() + "," +
    "abc".length().to_string() + "," +
    via_len("abc").to_string() + "," +
    "ab".to_bytes().slice(0, 1).to_string() + "," +
    via_slice_str("ab".to_bytes()) + "," +
    (42).to_string() + "," +
    via_sb_show(42) + "," +
    inh_pick.to_string() + "," +
    via_pick(B::{ x: 0 }).to_string() + "," +
    via_sb_biglen("hi") + "," +
    via_trim_add("hi").to_string() + "," +
    inh_trim.to_string() + "," +
    mb.to_string() + "," +
    via_neg_len_div("hi").to_string() + "," +
    p::via_make_div(0).to_string() + "," +
    via_trait_min(7, Holder::{ n: 0 }).to_string() + "," +
    make().length().to_string() + "," +
    p::A_m_B::tag().to_string() + "," +
    p_m_A::B::tag().to_string()
  io_println(w, res)
  0
}
EOF
wf > "$TMP_DIR/xr8/app2/src/main.pion" <<'EOF'
import "right"
import "left"
import "p_m_A"
import "p"

struct B { x : Int }
fn B::score(self : B) -> Int { 33 + self.x }
fn B::pick(self : B) -> Option[Int] { Some(33 + self.x) }
fn B::trim(self : B) -> Int { 7 + self.x }
impl right::A for B {
  fn score(self : B) -> Int { 22 + self.x }
}
impl left::A for B {
  fn score(self : B) -> Int { 11 + self.x }
}

trait CustomLen {
  fn length(self : Self) -> Int
}
impl CustomLen for String {
  fn length(self : String) -> Int { 77 }
}

trait CustomSlice {
  fn slice(self : Self, a : Int, b : Int) -> Bytes
}
impl CustomSlice for Bytes {
  fn slice(self : Bytes, _a : Int, _b : Int) -> Bytes { "Z".to_bytes() }
}

trait CustomShow {
  fn to_string(self : Self) -> String
}
impl CustomShow for Int {
  fn to_string(self : Int) -> String { "CUSTOM_INT" }
}

trait Pick {
  fn pick(self : Self) -> Option[Int]
}
impl Pick for B {
  fn pick(self : B) -> Option[Int] { Some(11 + self.x) }
}

trait BigLen {
  fn length(self : Self) -> Int64
}
impl BigLen for String {
  fn length(self : String) -> Int64 { 4294967296L }
}

trait IntTrim {
  fn trim(self : Self) -> Int
}
impl IntTrim for String {
  fn trim(self : String) -> Int { 7 }
}

trait PassthruSlice {
  fn slice(self : Self, a : Int, b : Int) -> Bytes
}
impl PassthruSlice for Bytes {
  fn slice(self : Bytes, _a : Int, _b : Int) -> Bytes { self }
}

trait NegLen {
  fn length(self : Self) -> Int
}
impl NegLen for String {
  fn length(self : String) -> Int { -3 }
}

struct Holder { mut n : Int }
trait BumpMin {
  fn min(self : Self, h : Holder) -> Int
}
impl BumpMin for Int {
  fn min(self : Int, h : Holder) -> Int {
    h.n = h.n + 1
    self
  }
}

fn make() -> String { "hi" }

fn call_left(d : dyn left::A) -> Int { d.score() }
fn call_right(d : dyn right::A) -> Int { d.score() }
fn via_left[T : left::A](x : T) -> Int { x.score() }
fn via_right[T : right::A](x : T) -> Int { x.score() }
fn via_len[T : CustomLen](s : T) -> Int { s.length() }
fn via_slice_str[T : CustomSlice](x : T) -> String { x.slice(0, 1).to_string() }
fn via_sb_show[T : CustomShow](x : T) -> String {
  let sb = StringBuilder()
  sb.write_string(x.to_string())
  sb.to_string()
}
fn via_pick[T : Pick](x : T) -> Int {
  match x.pick() {
    Some(v) => v
    None => -1
  }
}
fn via_sb_biglen[T : BigLen](x : T) -> String {
  let sb = StringBuilder()
  sb.write_string(x.length().to_string())
  sb.to_string()
}
fn via_trim_add[T : IntTrim](x : T) -> Int {
  x.trim() + 1 + 2
}
fn via_ro_slice[T : PassthruSlice](x : T) -> Bytes {
  let b = x.slice(0, 1)
  b[0] = 65 as Byte
  b
}
fn via_neg_len_div[T : NegLen](x : T) -> Int {
  let a = x.length() / 2
  let n = x.length()
  let b = n / 2
  a * 10 + b
}
fn via_trait_min[T : BumpMin](x : T, h : Holder) -> Int {
  let mut i = 0
  let mut acc = 0
  while i < 2 {
    let _ = x.min(h)
    acc = acc + h.n
    i = i + 1
  }
  acc
}

pub fn main(w : World) -> Int {
  let d1 : dyn left::A = B::{ x: 0 }
  let d2 : dyn right::A = B::{ x: 0 }
  let inh_pick = match (B::{ x: 0 }).pick() {
    Some(v) => v
    None => -1
  }
  let mb = via_ro_slice("xy".to_bytes())
  let inh_trim = B::{ x: 0 }.trim() + 1 + 2
  let res = "J3_XR8_2:" +
    B::{ x: 0 }.score().to_string() + "," +
    call_left(d1).to_string() + "," +
    call_right(d2).to_string() + "," +
    via_left(B::{ x: 0 }).to_string() + "," +
    via_right(B::{ x: 0 }).to_string() + "," +
    "abc".length().to_string() + "," +
    via_len("abc").to_string() + "," +
    "ab".to_bytes().slice(0, 1).to_string() + "," +
    via_slice_str("ab".to_bytes()) + "," +
    (42).to_string() + "," +
    via_sb_show(42) + "," +
    inh_pick.to_string() + "," +
    via_pick(B::{ x: 0 }).to_string() + "," +
    via_sb_biglen("hi") + "," +
    via_trim_add("hi").to_string() + "," +
    inh_trim.to_string() + "," +
    mb.to_string() + "," +
    via_neg_len_div("hi").to_string() + "," +
    p::via_make_div(0).to_string() + "," +
    via_trait_min(7, Holder::{ n: 0 }).to_string() + "," +
    make().length().to_string() + "," +
    p::A_m_B::tag().to_string() + "," +
    p_m_A::B::tag().to_string()
  io_println(w, res)
  0
}
EOF
for ORD in 1 2; do
  EXP_XR8="J3_XR8_${ORD}:33,11,22,11,22,3,77,a,Z,42,CUSTOM_INT,33,11,4294967296,10,10,Ay,-11,-1,3,2,11,22"
  "$PIONC" build -o "$TMP_DIR/xr8_app${ORD}_bin" "$TMP_DIR/xr8/app${ORD}"
  XR8_NAT="$("$TMP_DIR/xr8_app${ORD}_bin")"
  [ "$XR8_NAT" = "$EXP_XR8" ] || { echo "FAIL: xr8_${ORD} native dev: $XR8_NAT (want $EXP_XR8)" >&2; exit 1; }
  "$PIONC" build --release -o "$TMP_DIR/xr8_app${ORD}_rel_bin" "$TMP_DIR/xr8/app${ORD}"
  XR8_NAT_REL="$("$TMP_DIR/xr8_app${ORD}_rel_bin")"
  [ "$XR8_NAT_REL" = "$EXP_XR8" ] || { echo "FAIL: xr8_${ORD} native release: $XR8_NAT_REL (want $EXP_XR8)" >&2; exit 1; }
  "$PIONC" build --target wasm32 --emit-ssa "$TMP_DIR/xr8_app${ORD}.ssa" -o "$TMP_DIR/xr8_app${ORD}.wasm" "$TMP_DIR/xr8/app${ORD}"
  "$PIONC" build --release --target wasm32 -o "$TMP_DIR/xr8_app${ORD}_rel.wasm" "$TMP_DIR/xr8/app${ORD}"
  grep -Eq 'function w \$[^ ]*pion_pkg_app_impl_0_0P(13_left|25_left_u_u[0-9a-f]{8})_x3a_x3aA_N1_B_M5_score\(' "$TMP_DIR/xr8_app${ORD}.ssa" || { echo "FAIL: missing left::A impl def in xr8_${ORD}" >&2; grep 'impl_0_' "$TMP_DIR/xr8_app${ORD}.ssa" >&2 || true; exit 1; }
  grep -Eq 'function w \$[^ ]*pion_pkg_app_impl_0_0P(14_right|26_right_u_u[0-9a-f]{8})_x3a_x3aA_N1_B_M5_score\(' "$TMP_DIR/xr8_app${ORD}.ssa" || { echo "FAIL: missing right::A impl def in xr8_${ORD}" >&2; grep 'impl_0_' "$TMP_DIR/xr8_app${ORD}.ssa" >&2 || true; exit 1; }
  awk '/via_left__mono_/,/^}/' "$TMP_DIR/xr8_app${ORD}.ssa" | grep -Eq 'pion_pkg_app_impl_0_0P(13_left|25_left_u_u[0-9a-f]{8})_x3a_x3aA_N1_B_M5_score\(' || { echo "FAIL: via_left mono did not call left::A impl in xr8_${ORD}" >&2; awk '/via_left__mono_/,/^}/' "$TMP_DIR/xr8_app${ORD}.ssa" >&2 || true; exit 1; }
  awk '/via_right__mono_/,/^}/' "$TMP_DIR/xr8_app${ORD}.ssa" | grep -Eq 'pion_pkg_app_impl_0_0P(14_right|26_right_u_u[0-9a-f]{8})_x3a_x3aA_N1_B_M5_score\(' || { echo "FAIL: via_right mono did not call right::A impl in xr8_${ORD}" >&2; awk '/via_right__mono_/,/^}/' "$TMP_DIR/xr8_app${ORD}.ssa" >&2 || true; exit 1; }
  if awk '/^(export |weak )?function .*via_trim_add__mono_/,/^}/' "$TMP_DIR/xr8_app${ORD}.ssa" | grep -q 'pion_str_concat'; then
    echo "FAIL: via_trim_add mono miscompiled as string concat in xr8_${ORD}" >&2
    awk '/^(export |weak )?function .*via_trim_add__mono_/,/^}/' "$TMP_DIR/xr8_app${ORD}.ssa" >&2 || true
    exit 1
  fi
  awk '/^(export |weak )?function .*via_ro_slice__mono_/,/^}/' "$TMP_DIR/xr8_app${ORD}.ssa" | awk '/^@bytes_ro/{f=1; next} /^@|^}/{f=0} f' | grep -q 'call \$pion_panic(' || { echo "FAIL: via_ro_slice mono missing @bytes_ro -> call \$pion_panic( in xr8_${ORD}" >&2; awk '/^(export |weak )?function .*via_ro_slice__mono_/,/^}/' "$TMP_DIR/xr8_app${ORD}.ssa" >&2 || true; exit 1; }
  [ "$(awk '/^(export |weak )?function .*via_neg_len_div__mono_/,/^}/' "$TMP_DIR/xr8_app${ORD}.ssa" | grep -c '=w shr .*, 31$')" -ge 2 ] || { echo "FAIL: via_neg_len_div mono missing signed shr 31 bias in xr8_${ORD}" >&2; awk '/^(export |weak )?function .*via_neg_len_div__mono_/,/^}/' "$TMP_DIR/xr8_app${ORD}.ssa" >&2 || true; exit 1; }
  if awk '/^(export |weak )?function .*via_neg_len_div__mono_/,/^}/' "$TMP_DIR/xr8_app${ORD}.ssa" | grep -q '=w shr .*, 1$'; then
    echo "FAIL: via_neg_len_div mono unexpectedly used unsigned shr 1 in xr8_${ORD}" >&2
    awk '/^(export |weak )?function .*via_neg_len_div__mono_/,/^}/' "$TMP_DIR/xr8_app${ORD}.ssa" >&2 || true
    exit 1
  fi
  awk '/^(export |weak )?function .*via_make_div__mono_/,/^}/' "$TMP_DIR/xr8_app${ORD}.ssa" | grep -q '=w shr .*, 31$' || { echo "FAIL: via_make_div mono missing signed shr 31 bias in xr8_${ORD}" >&2; awk '/^(export |weak )?function .*via_make_div__mono_/,/^}/' "$TMP_DIR/xr8_app${ORD}.ssa" >&2 || true; exit 1; }
  awk '/^(export |weak )?function .*via_trait_min__mono_/,/^}/' "$TMP_DIR/xr8_app${ORD}.ssa" | awk '/^@wh_b_/{f=1; next} /^@|^}/{f=0} f' | grep -q 'call \$[^ ]*BumpMin.*min(' || { echo "FAIL: via_trait_min mono loop body missing BumpMin::min call in xr8_${ORD}" >&2; awk '/^(export |weak )?function .*via_trait_min__mono_/,/^}/' "$TMP_DIR/xr8_app${ORD}.ssa" >&2 || true; exit 1; }
  awk '/^(export |weak )?function .*via_trait_min__mono_/,/^}/' "$TMP_DIR/xr8_app${ORD}.ssa" | awk '/^@wh_b_/{f=1; next} /^@|^}/{f=0} f' | awk '/call \$[^ ]*BumpMin.*min\(/{seen=1; next} seen && /loadsw/{ok=1} END{exit(ok?0:1)}' || { echo "FAIL: via_trait_min mono hoisted h.n load out of loop in xr8_${ORD}" >&2; awk '/^(export |weak )?function .*via_trait_min__mono_/,/^}/' "$TMP_DIR/xr8_app${ORD}.ssa" >&2 || true; exit 1; }
  grep -Eq 'function w \$[^ ]*pion_pkg_(p|0L13_p_u_u[0-9a-f]{8})_m_A_m_B__tag\(' "$TMP_DIR/xr8_app${ORD}.ssa" || { echo "FAIL: missing p::A_m_B::tag def in xr8_${ORD}" >&2; grep '_tag(' "$TMP_DIR/xr8_app${ORD}.ssa" >&2 || true; exit 1; }
  grep -Eq 'function w \$[^ ]*pion_pkg_0L(7_p_um_uA|19_p_um_uA_u_u[0-9a-f]{8})_m_B__tag\(' "$TMP_DIR/xr8_app${ORD}.ssa" || { echo "FAIL: missing p_m_A::B::tag def in xr8_${ORD}" >&2; grep '_tag(' "$TMP_DIR/xr8_app${ORD}.ssa" >&2 || true; exit 1; }
  if command -v node >/dev/null 2>&1; then
    XR8_WASM="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/xr8_app${ORD}.wasm")"
    [ "$XR8_WASM" = "$EXP_XR8" ] || { echo "FAIL: xr8_${ORD} wasm32 dev: $XR8_WASM (want $EXP_XR8)" >&2; exit 1; }
    XR8_WASM_REL="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/xr8_app${ORD}_rel.wasm")"
    [ "$XR8_WASM_REL" = "$EXP_XR8" ] || { echo "FAIL: xr8_${ORD} wasm32 release: $XR8_WASM_REL (want $EXP_XR8)" >&2; exit 1; }
  fi
done
echo "PASS: J3 R8-R14 cross-pkg impl_method_sym, trait-bound dispatch priority, fusion/scalarization & probe/readonly guards (dev+release, both orders, Native + Wasm32 + SSA)"

# =====================================================================
# Part 4g: R15 cross-pkg mono alias-conflict & unqualified-call isolation
# =====================================================================
mkdir -p "$TMP_DIR/xr9/left/src" "$TMP_DIR/xr9/right/src" "$TMP_DIR/xr9/decoy/src" "$TMP_DIR/xr9/decoy2/src" "$TMP_DIR/xr9/modx/src" "$TMP_DIR/xr9/Tag/src" "$TMP_DIR/xr9/q/src" "$TMP_DIR/xr9/p/src" "$TMP_DIR/xr9/app/src"
wf > "$TMP_DIR/xr9/left/pion.toml" <<'EOF'
[package]
name = "left"
version = "0.1.0"
EOF
wf > "$TMP_DIR/xr9/left/src/lib.pion" <<'EOF'
pub fn make() -> String {
  let mut s = ""
  let mut i = 0
  while i < 6 {
    s = s + "a"
    i = i + 1
  }
  s
}
pub fn pick() -> Option[Int] { Some(6) }
EOF
wf > "$TMP_DIR/xr9/right/pion.toml" <<'EOF'
[package]
name = "right"
version = "0.1.0"
EOF
wf > "$TMP_DIR/xr9/right/src/lib.pion" <<'EOF'
pub fn make() -> String {
  let mut s = ""
  let mut i = 0
  while i < 2 {
    s = s + "x"
    i = i + 1
  }
  s
}
pub fn pick() -> Option[Int] { Some(2) }
EOF
wf > "$TMP_DIR/xr9/decoy/pion.toml" <<'EOF'
[package]
name = "decoy"
version = "0.1.0"
EOF
wf > "$TMP_DIR/xr9/decoy/src/lib.pion" <<'EOF'
pub fn make() -> String {
  let mut s = ""
  let mut i = 0
  while i < 2 {
    s = s + "y"
    i = i + 1
  }
  s
}
pub fn seed() -> Int { 99 }
pub fn Some(_n : Int) -> Option[Int] { Option::Some(99) }
pub let None : Option[Int] = Option::Some(88)
EOF
wf > "$TMP_DIR/xr9/decoy2/pion.toml" <<'EOF'
[package]
name = "decoy2"
version = "0.1.0"
EOF
wf > "$TMP_DIR/xr9/decoy2/src/lib.pion" <<'EOF'
pub fn One(_n : Int) -> Int { 99 }
pub let Zero : Int = 88
pub fn shared() -> Int { 29 }
EOF
wf > "$TMP_DIR/xr9/modx/pion.toml" <<'EOF'
[package]
name = "modx"
version = "0.1.0"
EOF
wf > "$TMP_DIR/xr9/modx/src/lib.pion" <<'EOF'
pub fn Make(v : Int) -> Int {
  let mut acc = 3
  let mut i = 0
  while i < 10 {
    acc = acc + v
    i = i + 1
  }
  acc
}
EOF
wf > "$TMP_DIR/xr9/p/pion.toml" <<'EOF'
[package]
name = "p"
version = "0.1.0"

[dependencies]
left = { path = "../left" }
modx = { path = "../modx" }
decoy = { path = "../decoy" }
decoy2 = { path = "../decoy2" }
EOF
wf > "$TMP_DIR/xr9/p/src/lib.pion" <<'EOF'
import "left" as x
import "modx" as X
import "decoy" as Option
import "decoy2" as Tag

pub enum Tag {
  One(Int)
  Zero
}

pub fn take_opt(v~ : Option[Int] = Option::Some(7)) -> Int {
  match v {
    Some(n) => n
    None => 0
  }
}

pub fn take_none(v~ : Option[Int] = Option::None) -> Int {
  match v {
    Some(n) => n
    None => 0
  }
}

pub fn take_tag(t~ : Tag = Tag::One(5)) -> Int {
  match t {
    Tag::One(n) => n
    Tag::Zero => 11
  }
}

pub fn take_tag_zero(t~ : Tag = Tag::Zero) -> Int {
  match t {
    Tag::One(n) => n
    Tag::Zero => 11
  }
}

pub fn Tag::seed() -> Int { 17 }
pub fn Tag::shared() -> Int { 31 }
pub fn local_seed() -> Int { Tag::seed() }
pub fn take_seed(n~ : Int = Tag::seed()) -> Int { n }
pub fn local_shared() -> Int { Tag::shared() }
pub fn take_shared(n~ : Int = Tag::shared()) -> Int { n }
pub fn take_seed_fn(f~ : () -> Int = Tag::seed) -> Int { f() }
pub fn local_shared_fn() -> Int {
  let f : () -> Int = Tag::shared
  f()
}
pub fn take_shared_fn(f~ : () -> Int = Tag::shared) -> Int { f() }
pub fn local_shared_fn_mono[T : ForceMono](t : T) -> Int {
  let f : () -> Int = Tag::shared
  f() + t.tag()
}
pub fn local_seed_fn_mono[T : ForceMono](t : T) -> Int {
  let f : () -> Int = Tag::seed
  f() + t.tag()
}

fn make() -> String {
  let mut s = ""
  let mut i = 0
  while i < 6 {
    s = s + "p"
    i = i + 1
  }
  s
}

fn seed() -> Int { 7 }
fn take(n~ : Int = seed()) -> Int { n }

pub trait ForceMono {
  fn tag(self : Self) -> Int
}
impl ForceMono for Int {
  fn tag(self : Int) -> Int { 0 }
}

pub fn via_alias_div[T : ForceMono](t : T) -> Int {
  x::make().length() / 2 + t.tag()
}

pub fn via_self_div[T : ForceMono](t : T) -> Int {
  make().length() / 2 + t.tag()
}

pub fn via_def[T : ForceMono](t : T) -> Int {
  take() + t.tag()
}

pub fn via_pick_opt[T : ForceMono](t : T) -> Int {
  let base = match x::pick() {
    Some(v) => v
    None => -1
  }
  base + t.tag()
}

pub fn via_enum_clash[T : ForceMono](t : T) -> Int {
  X::Make(7) + t.tag()
}
EOF
wf > "$TMP_DIR/xr9/Tag/pion.toml" <<'EOF'
[package]
name = "Tag"
version = "0.1.0"
EOF
wf > "$TMP_DIR/xr9/Tag/src/lib.pion" <<'EOF'
pub fn shared() -> Int { 29 }
EOF
wf > "$TMP_DIR/xr9/q/pion.toml" <<'EOF'
[package]
name = "q"
version = "0.1.0"

[dependencies]
Tag = { path = "../Tag" }
EOF
wf > "$TMP_DIR/xr9/q/src/lib.pion" <<'EOF'
import "Tag" as other

pub enum Tag {
  Zero
}

pub fn Tag::shared() -> Int { 31 }

pub trait QMono {
  fn tag(self : Self) -> Int
}
impl QMono for Int {
  fn tag(self : Int) -> Int { 0 }
}

pub fn local_tag_fn() -> Int {
  let f : () -> Int = Tag::shared
  f()
}
pub fn local_other_fn() -> Int {
  let g : () -> Int = other::shared
  g()
}
pub fn mono_tag_fn[T : QMono](t : T) -> Int {
  let f : () -> Int = Tag::shared
  f() + t.tag()
}
pub fn mono_other_fn[T : QMono](t : T) -> Int {
  let g : () -> Int = other::shared
  g() + t.tag()
}
pub fn take_tag_fn(f~ : () -> Int = Tag::shared) -> Int { f() }
pub fn take_other_fn(g~ : () -> Int = other::shared) -> Int { g() }
EOF
wf > "$TMP_DIR/xr9/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
p = { path = "../p" }
q = { path = "../q" }
right = { path = "../right" }
decoy = { path = "../decoy" }
EOF
wf > "$TMP_DIR/xr9/app/src/main.pion" <<'EOF'
import "p" as lib
import "q"
import "right" as x
import "decoy" as p

enum X {
  Make(Int)
}

pub fn main(w : World) -> Int {
  let r1 = lib::via_alias_div(0)
  let r2 = lib::via_self_div(0)
  let r3 = x::make().length() / 2
  let r4 = p::make().length() / 2
  let r5 = lib::via_def(0)
  let r6 = lib::via_pick_opt(0)
  let r7 = lib::via_enum_clash(0)
  let e = X::Make(5)
  let r8 = match e {
    X::Make(v) => v
  }
  let r9 = lib::take_opt()
  let r10 = lib::take_opt(v=Option::Some(7))
  let r11 = lib::take_none()
  let r12 = lib::take_none(v=Option::None)
  let r13 = lib::take_tag()
  let r14 = lib::take_tag_zero()
  let r15 = lib::local_seed()
  let r16 = lib::take_seed()
  let r17 = lib::local_shared()
  let r18 = lib::take_shared()
  let r19 = lib::take_seed_fn()
  let r20 = lib::local_shared_fn()
  let r21 = lib::take_shared_fn()
  let r22 = lib::local_shared_fn_mono(0)
  let r23 = lib::local_seed_fn_mono(0)
  let r24 = q::local_tag_fn()
  let r25 = q::local_other_fn()
  let r26 = q::mono_tag_fn(0)
  let r27 = q::mono_other_fn(0)
  let r28 = q::take_tag_fn()
  let r29 = q::take_other_fn()
  io_println(
    w,
    "J3_XR9:" +
    r1.to_string() + "," +
    r2.to_string() + "," +
    r3.to_string() + "," +
    r4.to_string() + "," +
    r5.to_string() + "," +
    r6.to_string() + "," +
    r7.to_string() + "," +
    r8.to_string() + "," +
    r9.to_string() + "," +
    r10.to_string() + "," +
    r11.to_string() + "," +
    r12.to_string() + "," +
    r13.to_string() + "," +
    r14.to_string() + "," +
    r15.to_string() + "," +
    r16.to_string() + "," +
    r17.to_string() + "," +
    r18.to_string() + "," +
    r19.to_string() + "," +
    r20.to_string() + "," +
    r21.to_string() + "," +
    r22.to_string() + "," +
    r23.to_string() + "," +
    r24.to_string() + "," +
    r25.to_string() + "," +
    r26.to_string() + "," +
    r27.to_string() + "," +
    r28.to_string() + "," +
    r29.to_string(),
  )
  0
}
EOF
EXP_XR9="J3_XR9:3,3,1,1,7,6,73,5,7,7,0,0,5,11,17,17,29,29,17,29,29,29,17,31,29,31,29,31,29"
"$PIONC" build -o "$TMP_DIR/xr9_app_bin" "$TMP_DIR/xr9/app"
XR9_NAT="$("$TMP_DIR/xr9_app_bin")"
[ "$XR9_NAT" = "$EXP_XR9" ] || { echo "FAIL: xr9 native dev: $XR9_NAT (want $EXP_XR9)" >&2; exit 1; }
"$PIONC" build --release -o "$TMP_DIR/xr9_app_rel_bin" "$TMP_DIR/xr9/app"
XR9_NAT_REL="$("$TMP_DIR/xr9_app_rel_bin")"
[ "$XR9_NAT_REL" = "$EXP_XR9" ] || { echo "FAIL: xr9 native release: $XR9_NAT_REL (want $EXP_XR9)" >&2; exit 1; }
"$PIONC" build --target wasm32 --emit-ssa "$TMP_DIR/xr9_app.ssa" -o "$TMP_DIR/xr9_app.wasm" "$TMP_DIR/xr9/app"
"$PIONC" build --release --target wasm32 --emit-ssa "$TMP_DIR/xr9_app_rel.ssa" -o "$TMP_DIR/xr9_app_rel.wasm" "$TMP_DIR/xr9/app"
awk '/^(export |weak )?function .*via_alias_div__mono_/,/^}/' "$TMP_DIR/xr9_app.ssa" | grep -Eq 'call \$[^ ]*pion_pkg_(left|0L16_left_u_u[0-9a-f]{8})_fn_make\(' || { echo "FAIL: via_alias_div mono did not call left::make" >&2; awk '/^(export |weak )?function .*via_alias_div__mono_/,/^}/' "$TMP_DIR/xr9_app.ssa" >&2 || true; exit 1; }
if awk '/^(export |weak )?function .*via_alias_div__mono_/,/^}/' "$TMP_DIR/xr9_app.ssa" | grep -Eq 'call \$[^ ]*right.*make\('; then
  echo "FAIL: via_alias_div mono hijacked by caller alias right::make" >&2
  awk '/^(export |weak )?function .*via_alias_div__mono_/,/^}/' "$TMP_DIR/xr9_app.ssa" >&2 || true
  exit 1
fi
awk '/^(export |weak )?function .*via_self_div__mono_/,/^}/' "$TMP_DIR/xr9_app.ssa" | grep -Eq 'call \$[^ ]*pion_pkg_(p|0L13_p_u_u[0-9a-f]{8})_fn_make' || { echo "FAIL: via_self_div mono did not call p::make" >&2; awk '/^(export |weak )?function .*via_self_div__mono_/,/^}/' "$TMP_DIR/xr9_app.ssa" >&2 || true; exit 1; }
if awk '/^(export |weak )?function .*via_self_div__mono_/,/^}/' "$TMP_DIR/xr9_app.ssa" | grep -Eq 'call \$[^ ]*decoy.*make'; then
  echo "FAIL: via_self_div mono hijacked by caller alias p->decoy::make" >&2
  awk '/^(export |weak )?function .*via_self_div__mono_/,/^}/' "$TMP_DIR/xr9_app.ssa" >&2 || true
  exit 1
fi
awk '/^(export |weak )?function .*via_enum_clash__mono_/,/^}/' "$TMP_DIR/xr9_app.ssa" | grep -Eq 'call \$[^ ]*pion_pkg_(modx|0L16_modx_u_u[0-9a-f]{8})_fn_Make\(' || { echo "FAIL: via_enum_clash mono did not call modx::Make" >&2; awk '/^(export |weak )?function .*via_enum_clash__mono_/,/^}/' "$TMP_DIR/xr9_app.ssa" >&2 || true; exit 1; }
VIA_PICK_BODY="$(awk '/^(export |weak )?function .*via_pick_opt__mono_/,/^}/' "$TMP_DIR/xr9_app_rel.ssa")"
[ -n "$VIA_PICK_BODY" ] || { echo "FAIL: via_pick_opt mono missing from xr9_app_rel.ssa" >&2; exit 1; }
if printf '%s\n' "$VIA_PICK_BODY" | grep -Eq 'call \$[^ ]*pick\(|pion_alloc|pion_box'; then
  echo "FAIL: via_pick_opt mono in release mode missed scalarization" >&2
  printf '%s\n' "$VIA_PICK_BODY" >&2
  exit 1
fi
if command -v node >/dev/null 2>&1; then
  XR9_WASM="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/xr9_app.wasm")"
  [ "$XR9_WASM" = "$EXP_XR9" ] || { echo "FAIL: xr9 wasm32 dev: $XR9_WASM (want $EXP_XR9)" >&2; exit 1; }
  XR9_WASM_REL="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/xr9_app_rel.wasm")"
  [ "$XR9_WASM_REL" = "$EXP_XR9" ] || { echo "FAIL: xr9 wasm32 release: $XR9_WASM_REL (want $EXP_XR9)" >&2; exit 1; }
fi
echo "PASS: J3 R15-R20 cross-pkg mono alias-conflict, strict lexical alias lookup, canonical default-arg priority, value-pos EPath order, scalarization & enum-clash isolation (dev+release, Native + Wasm32 + SSA)"

}

bytes_cases() {
# =====================================================================
# Part 5: extract-lean CLI smoke test
# =====================================================================
mkdir -p "$TMP_DIR/lean_pkg/src" "$TMP_DIR/lean_out"
wf > "$TMP_DIR/lean_pkg/pion.toml" <<'EOF'
[package]
name = "imm_lean"
version = "0.1.0"
EOF
wf > "$TMP_DIR/lean_pkg/src/lib.pion" <<'EOF'
#verify
pub fn sum_imm(xs : ImmArray[Int]) -> Int {
  let mut s = 0
  for v in xs {
    s = s + v
  }
  s
}
EOF
LEAN_JSON="$("$PIONC" extract-lean --json --out "$TMP_DIR/lean_out" "$TMP_DIR/lean_pkg")"
echo "$LEAN_JSON" | grep -q '"ok":true' || { echo "FAIL: extract-lean: $LEAN_JSON" >&2; exit 1; }
grep -q "Pion.ImmArray" "$TMP_DIR/lean_out/ImmLean/Funs.lean" || { echo "FAIL: missing Pion.ImmArray in Funs.lean" >&2; exit 1; }
echo "PASS: J3 extract-lean CLI"

# =====================================================================
# Part 6: Issue #500 Phase 2 — ImmBytes & ImmBytesView (Native dev+rel+MT+mmap + Wasm32 + pure-Wasm 0-import)
# =====================================================================
wf > "$TMP_DIR/ib_core.pion" <<'EOF'
#derive(Eq)
val struct BinMsg {
  buf : ImmBytes
  slice : ImmBytesView
}

fn sum_view(into v : ImmBytesView) -> Int {
  let mut s = 0
  let mut i = 0
  while i < v.length() {
    s = s + v[i].to_int()
    i = i + 1
  }
  s
}

fn check(cond : Bool, msg : String) -> Unit {
  if !cond { panic("ib_core: " + msg) }
}

pub fn main(w : World) -> Int {
  // 1. Basic ImmBytes & ImmBytesView ops (Native dev+rel + Wasm32 parity)
  let e = ImmBytes::new()
  check(e.is_empty() && e.length() == 0, "empty ImmBytes")
  let b = Bytes::new(8)
  b[0] = b'\x01'; b[1] = b'\x02'; b[2] = b'\x03'; b[3] = b'\x04'
  b[4] = b'A'; b[5] = b'B'; b[6] = b'C'; b[7] = b'D'
  check(!b.is_empty(), "b non-empty")
  let im1 = b.to_imm()
  b[0] = b'\x99'
  check(im1[0] == b'\x01' && im1.read_u32_le(0) == 0x04030201U, "to_imm isolated + read_u32_le")
  let im2 = b.take_imm()
  check(b.is_empty() && b.length() == 0, "take_imm clears receiver")
  check(im2.length() == 8 && im2[0] == b'\x99' && im2[4] == b'A', "take_imm contents")

  // Aliased take_imm
  let ba = Bytes::new(4)
  ba[0] = b'X'; ba[1] = b'Y'; ba[2] = b'Z'; ba[3] = b'!'
  let ba_alias = ba
  let ima = ba.take_imm()
  check(ba.length() == 0 && ba_alias.length() == 0, "aliased take_imm clears")
  check(ima.to_string() == "XYZ!", "aliased take_imm contents")

  // StringBuilder::take_imm_bytes + write_bytes(ImmBytes) + reuse
  let sb = StringBuilder::new()
  sb.write_string("hello ")
  sb.write_bytes(ima)
  let sb_im = sb.take_imm_bytes()
  check(sb.length() == 0, "take_imm_bytes clears sb")
  check(sb_im.to_string() == "hello XYZ!", "take_imm_bytes contents")
  sb.write_string("reused")
  check(sb.to_string() == "reused" && sb_im.to_string() == "hello XYZ!", "sb reuse isolated")

  // Slice, concat, copy, to_bytes, blit_to, ImmBytesView & #into
  let s1 = ImmBytes::from_string("ab")
  let s2 = ImmBytes::from_string("cd")
  let s12 = s1.concat(s2)
  check(s12 == ImmBytes::from_string("abcd") && s12 != s1, "ImmBytes eq/concat")
  check(s12.slice(1, 3).to_string() == "bc", "ImmBytes slice")
  let s12_cp = s12.copy()
  check(s12_cp == s12, "ImmBytes copy")
  let mut_copy = s12.to_bytes()
  mut_copy[0] = b'Z'
  check(s12[0] == b'a' && mut_copy[0] == b'Z', "to_bytes isolated")

  let v1 = s12.as_view()
  let v2 = s12.view(1, 4).subview(0, 2)
  check(v1.length() == 4 && v2.length() == 2 && v2.to_string() == "bc", "ImmBytesView subview")
  check(v2 == s12.view(1, 3) && v2 != v1, "ImmBytesView eq")
  check(v2.to_imm_bytes() == ImmBytes::from_string("bc"), "to_imm_bytes")
  check(v2.to_bytes().to_string() == "bc", "view to_bytes")
  check(sum_view(s12) == 97 + 98 + 99 + 100, "#into ImmBytes -> ImmBytesView")

  let dst = Bytes::new(4)
  s12.blit_to(dst, 2, 0, 2)
  v2.blit_to(dst, 0, 2, 2)
  check(dst.to_string() == "cdbc", "blit_to")

  // SIMD read-only consumer on ImmBytes
  let qb = Bytes::new(4)
  qb[0] = b'\x02'; qb[1] = b'\x03'; qb[2] = b'\x04'; qb[3] = b'\x05'
  let qim = qb.take_imm()
  let xv : Array[Int8] = [10, 20, 30, 40]
  let dot = simd_dot_i8_bytes(qim, 0, xv, 0, 4)
  check(dot == 20 + 60 + 120 + 200, "simd_dot_i8_bytes(ImmBytes)")

  io_println(w, "IB_CORE_OK:" + s12.to_string() + ":" + dot.to_string())
  0
}
EOF
"$PIONC" build -o "$TMP_DIR/ib_core_dev" "$TMP_DIR/ib_core.pion"
IB_DEV="$("$TMP_DIR/ib_core_dev")"
[ "$IB_DEV" = "IB_CORE_OK:abcd:400" ] || { echo "FAIL: ib_core dev: $IB_DEV" >&2; exit 1; }
"$PIONC" build --release -o "$TMP_DIR/ib_core_rel" "$TMP_DIR/ib_core.pion"
IB_REL="$("$TMP_DIR/ib_core_rel")"
[ "$IB_REL" = "IB_CORE_OK:abcd:400" ] || { echo "FAIL: ib_core rel: $IB_REL" >&2; exit 1; }
if command -v node >/dev/null 2>&1; then
  "$PIONC" build --target wasm32 --release -o "$TMP_DIR/ib_core.wasm" "$TMP_DIR/ib_core.pion"
  IB_WASM="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/ib_core.wasm")"
  [ "$IB_WASM" = "IB_CORE_OK:abcd:400" ] || { echo "FAIL: ib_core wasm32: $IB_WASM" >&2; exit 1; }
fi

# Native MT + fs_mmap_ro O(1) to_imm + unique mmap take_imm + ImmBytesView deep-freeze across threads
wf > "$TMP_DIR/ib_mt.pion" <<'EOF'
val struct Job {
  data : ImmBytes
  window : ImmBytesView
}

fn check_mt(cond : Bool, msg : String) -> Unit {
  if !cond { panic("ib_mt: " + msg) }
}

pub fn main(w : World) -> Int {
  let path = match env_get(w, "PION_IB_MMAP_FILE") {
    Some(p) => p
    None => panic("missing PION_IB_MMAP_FILE")
  }
  let payload = ImmBytes::from_string("0123456789ABCDEF0123456789ABCDEF")
  let wr = fs_write_atomic_bytes(path, payload)
  check_mt(wr.is_ok(), "fs_write_atomic_bytes(ImmBytes)")

  let mm = match fs_mmap_ro(path) {
    Ok(b) => b
    Err(e) => panic("fs_mmap_ro: " + e)
  }
  let im_mm = mm.to_imm()
  let full_view = im_mm.view(4, 20)
  let ch : Channel[Int] = Channel::new(16)
  let m : Mutex[ImmBytes] = Mutex::new(im_mm)
  scope(w, fn(s) {
    let mut t = 0
    while t < 4 {
      let off = t * 4
      let j = Job::{ data: im_mm, window: full_view.subview(off, off + 4) }
      spawn(s, fn() {
        let mut acc = 0
        let mut r = 0
        while r < 25 {
          let lb = Bytes::new(8)
          lb[0] = b'\x07'
          let li = lb.take_imm()
          acc = acc + li[0].to_int() + j.window[0].to_int() + j.data[r].to_int()
          r = r + 1
        }
        let mlen = m.with_lock(fn(x) { x.length() })
        let _ = ch.send(acc + mlen)
      })
      t = t + 1
    }
  })
  let mut ok_cnt = 0
  let mut i = 0
  while i < 4 {
    let v = match ch.recv() {
      Some(x) => x
      None => 0
    }
    if v > 0 { ok_cnt = ok_cnt + 1 }
    i = i + 1
  }
  check_mt(ok_cnt == 4, "4 workers finished")

  // Second fs_mmap_ro -> O(1) to_imm() + independent mutable to_bytes()
  let mm2 = match fs_mmap_ro(path) {
    Ok(b) => b
    Err(e) => panic("fs_mmap_ro2: " + e)
  }
  let shared2 = mm2.to_imm()
  check_mt(shared2 == payload, "mmap to_imm matches payload")
  let mut_b = shared2.to_bytes()
  mut_b[0] = b'!'
  check_mt(shared2[0] == b'0' && mut_b[0] == b'!', "mmap ImmBytes to_bytes is writable copy")
  io_println(w, "IB_MT_OK:" + ok_cnt.to_string())
  0
}
EOF
"$PIONC" build --release -o "$TMP_DIR/ib_mt_rel" "$TMP_DIR/ib_mt.pion"
IB_MT_OUT="$(PION_IB_MMAP_FILE="$TMP_DIR/ib_mmap.bin" "$TMP_DIR/ib_mt_rel")"
[ "$IB_MT_OUT" = "IB_MT_OK:4" ] || { echo "FAIL: ib_mt_rel: $IB_MT_OUT" >&2; exit 1; }

# Adversarial: fs_mmap_ro Bytes::take_imm MUST trap deterministically (read-only mmap cannot be mutated)
wf > "$TMP_DIR/ib_mmap_alias_trap.pion" <<'EOF'
pub fn main(w : World) -> Int {
  let path = match env_get(w, "PION_IB_MMAP_FILE") {
    Some(p) => p
    None => panic("missing PION_IB_MMAP_FILE")
  }
  let mm = match fs_mmap_ro(path) {
    Ok(b) => b
    Err(e) => panic("fs_mmap_ro: " + e)
  }
  let _bad = mm.take_imm()
  0
}
EOF
"$PIONC" build --release -o "$TMP_DIR/ib_mmap_trap" "$TMP_DIR/ib_mmap_alias_trap.pion"
if PION_IB_MMAP_FILE="$TMP_DIR/ib_mmap.bin" "$TMP_DIR/ib_mmap_trap" >/dev/null 2>&1; then
  echo "FAIL: aliased mmap Bytes::take_imm should have trapped" >&2
  exit 1
fi

# Adversarial: cross-fn BytesView + take_imm (no UAF on stack-agg view),
# loop callee steal(b) + while-BCE / header hoisting, and same-fn aliased take_imm
wf > "$TMP_DIR/ib_xcall_uaf.pion" <<'EOF'
fn steal_bytes(b : Bytes) -> Int {
  let im = b.take_imm()
  im.length()
}

pub fn main(w : World) -> Int {
  // 1. Cross-fn take_imm while BytesView is live (view MUST retain owner RC)
  let b1 = Bytes::new(32)
  b1[0] = b'\x07'
  let v1 = b1.as_view()
  let n1 = steal_bytes(b1)
  let x1 = Bytes::new(32)
  x1[0] = b'\x55'
  let before1 = v1[0].to_int()
  x1[0] = b'\x66'
  let after1 = v1[0].to_int()

  // 2. While loop calling steal_bytes(b) (must not hoist stale len/data across call)
  let b2 = Bytes::new(64)
  let mut k = 0
  while k < 64 { b2[k] = b'\x01'; k = k + 1 }
  let mut s2 = 0
  let mut i = 0
  let n2 = b2.length()
  while i < n2 {
    if i == 3 {
      s2 = s2 + steal_bytes(b2) * 1000
      let x2 = Bytes::new(64)
      x2[10] = b'\x55'
      s2 = s2 + x2.length() * 0
    }
    if i < b2.length() { s2 = s2 + b2[i].to_int() } else { s2 = s2 + 0 }
    i = i + 1
  }
  let c2 = Bytes::new(64)
  let mut q = 0
  while q < 64 { c2[q] = b'\x02'; q = q + 1 }
  let mut j = 0
  let mut t2 = 0
  while j < c2.length() {
    t2 = t2 + c2[j].to_int()
    if j == 5 { t2 = t2 + steal_bytes(c2) * 1000 }
    j = j + 1
  }

  // 3. Aliased Bytes + loop callee steal_bytes(b)
  let b3 = Bytes::new(64)
  let alias3 = b3
  let mut k3 = 0
  while k3 < 64 { b3[k3] = b'\x01'; k3 = k3 + 1 }
  let mut s3 = 0
  let mut i3 = 0
  while i3 < b3.length() {
    s3 = s3 + b3[i3].to_int()
    if i3 == 3 { s3 = s3 + steal_bytes(b3) * 1000 }
    i3 = i3 + 1
  }

  // 4. Same-fn aliased take_imm inside while loop
  let b4 = Bytes::new(64)
  let alias4 = b4
  let mut k4 = 0
  while k4 < 64 { b4[k4] = b'\x01'; k4 = k4 + 1 }
  let mut s4 = 0
  let mut i4 = 0
  while i4 < b4.length() {
    s4 = s4 + b4[i4].to_int()
    if i4 == 2 {
      let im4 = alias4.take_imm()
      s4 = s4 + im4.length() * 1000
    }
    i4 = i4 + 1
  }

  io_println(
    w,
    "IB_XCALL:" +
      before1.to_string() + "," + after1.to_string() + "," + n1.to_string() +
      "|" + s2.to_string() + ":" + t2.to_string() +
      "|" + s3.to_string() + ":" + alias3.length().to_string() +
      "|" + s4.to_string() + ":" + alias4.length().to_string(),
  )
  0
}
EOF
EXP_XCALL="IB_XCALL:7,7,32|64003:64012|64004:0|64003:0"
"$PIONC" build -o "$TMP_DIR/ib_xcall_dev" "$TMP_DIR/ib_xcall_uaf.pion"
GOT_XCALL_DEV="$("$TMP_DIR/ib_xcall_dev")"
[ "$GOT_XCALL_DEV" = "$EXP_XCALL" ] || { echo "FAIL: ib_xcall dev: got $GOT_XCALL_DEV expected $EXP_XCALL" >&2; exit 1; }
"$PIONC" build --release -o "$TMP_DIR/ib_xcall_rel" "$TMP_DIR/ib_xcall_uaf.pion"
GOT_XCALL_REL="$("$TMP_DIR/ib_xcall_rel")"
[ "$GOT_XCALL_REL" = "$EXP_XCALL" ] || { echo "FAIL: ib_xcall rel: got $GOT_XCALL_REL expected $EXP_XCALL" >&2; exit 1; }
if command -v node >/dev/null 2>&1; then
  "$PIONC" build --target wasm32 --release -o "$TMP_DIR/ib_xcall.wasm" "$TMP_DIR/ib_xcall_uaf.pion"
  GOT_XCALL_WASM="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/ib_xcall.wasm")"
  [ "$GOT_XCALL_WASM" = "$EXP_XCALL" ] || { echo "FAIL: ib_xcall wasm32: got $GOT_XCALL_WASM expected $EXP_XCALL" >&2; exit 1; }
fi

# Adversarial: straight-line OOB cache MUST clear after Bytes::take_imm
wf > "$TMP_DIR/ib_oob_after_take.pion" <<'EOF'
pub fn main(w : World) -> Int {
  let b = Bytes::new(8)
  b[0] = b'\x41'
  let first = b[0].to_int()
  let _im = b.take_imm()
  let bad = b[0].to_int()
  io_println(w, (first + bad).to_string())
  0
}
EOF
"$PIONC" build --release -o "$TMP_DIR/ib_oob_after_take" "$TMP_DIR/ib_oob_after_take.pion"
if "$TMP_DIR/ib_oob_after_take" >/dev/null 2>&1; then
  echo "FAIL: indexing Bytes after take_imm should have panicked OOB" >&2
  exit 1
fi

# Adversarial: multi-hop, closure, struct-field, view+owner callee, and cross-callee OOB
wf > "$TMP_DIR/ib_xcall_deep.pion" <<'EOF'
fn consume(b : Bytes) -> Int { let im = b.take_imm(); im.length() }
fn mid(b : Bytes) -> Int { consume(b) + 1 }
struct Holder { buf : Bytes }
fn hconsume(h : Holder) -> Int { let im = h.buf.take_imm(); im.length() }
fn peek(v : BytesView, b : Bytes) -> Int {
  let k = consume(b)
  let x = Bytes::new(32)
  x[0] = b'\x55'
  v[0].to_int() * 1000 + k + x[0].to_int() * 0
}
fn steal2(b : Bytes) -> Int { consume(b) }
fn hsteal(h : Holder) -> Int { let im = h.buf.take_imm(); im.length() }

pub fn main(w : World) -> Int {
  // A: view in outer block, take_imm via 2-level call in nested if
  let b = Bytes::new(32)
  b[0] = b'\x07'
  let v = b.as_view()
  let mut n = 0
  if v.length() > 0 { n = mid(b) }
  let x = Bytes::new(32)
  x[0] = b'\x55'
  let ra = v[0].to_int()
  // B: closure performs take_imm
  let c = Bytes::new(32)
  c[0] = b'\x08'
  let cv = c.view(0, 4)
  let f = fn() -> Int { consume(c) }
  let nb = f()
  let y = Bytes::new(32)
  y[0] = b'\x66'
  let rb = cv[0].to_int()
  // C: view passed with owner; callee takes and frees before reading view
  let d = Bytes::new(32)
  d[0] = b'\x09'
  let rc = peek(d.as_view(), d)
  // D: struct field Bytes, view of field, take via holder
  let h = Holder::{ buf: Bytes::new(32) }
  h.buf[0] = b'\x0a'
  let hv = h.buf.as_view()
  let nh = hconsume(h)
  let z = Bytes::new(32)
  z[0] = b'\x77'
  let rd = hv[0].to_int()
  // E: 2-level call and struct-field take_imm inside while loops
  let lb = Bytes::new(64)
  let mut k = 0
  while k < 64 { lb[k] = b'\x01'; k = k + 1 }
  let mut ls = 0
  let mut i = 0
  while i < lb.length() {
    ls = ls + lb[i].to_int()
    if i == 3 { ls = ls + steal2(lb) * 1000; let g = Bytes::new(64); g[1] = b'\x55'; ls = ls + g.length() * 0 }
    i = i + 1
  }
  let lh = Holder::{ buf: Bytes::new(64) }
  let mut q = 0
  while q < 64 { lh.buf[q] = b'\x02'; q = q + 1 }
  let mut lt = 0
  let mut j = 0
  while j < lh.buf.length() {
    lt = lt + lh.buf[j].to_int()
    if j == 5 { lt = lt + hsteal(lh) * 1000 }
    j = j + 1
  }
  io_println(
    w,
    "IB_DEEP:" +
      ra.to_string() + "," + n.to_string() +
      "|" + rb.to_string() + "," + nb.to_string() +
      "|" + rc.to_string() +
      "|" + rd.to_string() + "," + nh.to_string() +
      "|" + ls.to_string() + ":" + lt.to_string() +
      "|" + x[0].to_int().to_string() + y[0].to_int().to_string() + z[0].to_int().to_string(),
  )
  0
}
EOF
EXP_DEEP="IB_DEEP:7,33|8,32|9032|10,32|64004:64012|85102119"
"$PIONC" build -o "$TMP_DIR/ib_deep_dev" "$TMP_DIR/ib_xcall_deep.pion"
GOT_DEEP_DEV="$("$TMP_DIR/ib_deep_dev")"
[ "$GOT_DEEP_DEV" = "$EXP_DEEP" ] || { echo "FAIL: ib_deep dev: got $GOT_DEEP_DEV expected $EXP_DEEP" >&2; exit 1; }
"$PIONC" build --release -o "$TMP_DIR/ib_deep_rel" "$TMP_DIR/ib_xcall_deep.pion"
GOT_DEEP_REL="$("$TMP_DIR/ib_deep_rel")"
[ "$GOT_DEEP_REL" = "$EXP_DEEP" ] || { echo "FAIL: ib_deep rel: got $GOT_DEEP_REL expected $EXP_DEEP" >&2; exit 1; }
if command -v node >/dev/null 2>&1; then
  "$PIONC" build --target wasm32 --release -o "$TMP_DIR/ib_deep.wasm" "$TMP_DIR/ib_xcall_deep.pion"
  GOT_DEEP_WASM="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/ib_deep.wasm")"
  [ "$GOT_DEEP_WASM" = "$EXP_DEEP" ] || { echo "FAIL: ib_deep wasm32: got $GOT_DEEP_WASM expected $EXP_DEEP" >&2; exit 1; }
fi

wf > "$TMP_DIR/ib_xcall_oob.pion" <<'EOF'
fn steal(b : Bytes) -> Int { let im = b.take_imm(); im.length() }
pub fn main(w : World) -> Int {
  let e = Bytes::new(8)
  e[2] = b'\x03'
  let a = e[2].to_int()
  let _ = steal(e)
  let z = e[2].to_int()
  io_println(w, "bad:" + a.to_string() + z.to_string())
  0
}
EOF
"$PIONC" build --release -o "$TMP_DIR/ib_xcall_oob_rel" "$TMP_DIR/ib_xcall_oob.pion"
if "$TMP_DIR/ib_xcall_oob_rel" >/dev/null 2>&1; then
  echo "FAIL: indexing Bytes after callee take_imm should have panicked OOB" >&2
  exit 1
fi

# Deterministic perf gate: pure callees (sum4/tick/clock_monotonic_us/io_println)
# MUST keep zero-RC stack BytesView (0 heap view allocs) AND TBytes loop hoisting
wf > "$TMP_DIR/ib_bv_stack_gate.pion" <<'EOF'
fn sum4(v : BytesView) -> Int { v[0].to_int() + v[1].to_int() + v[2].to_int() + v[3].to_int() }
fn tick(x : Int) -> Int { if x % 1000003 == 0 { x + 1 } else { x } }
fn scan_pure_bytes(b : Bytes) -> Int {
  let mut s = 0
  let mut i = 0
  while i < b.length() {
    s = tick(s + b[i].to_int())
    i = i + 1
  }
  s
}
pub fn main(w : World) -> Int {
  let b = Bytes::new(256)
  let mut k = 0
  while k < 256 { b[k] = (k % 251).to_byte(); k = k + 1 }
  let t0 = clock_monotonic_us()
  let mut acc = 0
  let mut r = 0
  while r < 4 {
    let mut i = 0
    while i + 4 <= 256 {
      let v = b.view(i, i + 4)
      acc = acc + sum4(v)
      i = i + 4
    }
    acc = tick(acc)
    r = r + 1
  }
  let s2 = scan_pure_bytes(b)
  let t1 = clock_monotonic_us()
  io_println(w, "BV_GATE:" + acc.to_string() + ":" + s2.to_string() + ":" + (t1 >= t0).to_string())
  0
}
EOF
"$PIONC" build --release --emit-ssa "$TMP_DIR/ib_bv_stack_gate.ssa" -o "$TMP_DIR/ib_bv_stack_gate_bin" "$TMP_DIR/ib_bv_stack_gate.pion"
GOT_BV_GATE="$("$TMP_DIR/ib_bv_stack_gate_bin")"
[ "$GOT_BV_GATE" = "BV_GATE:125540:31386:true" ] || { echo "FAIL: ib_bv_stack_gate: $GOT_BV_GATE" >&2; exit 1; }
BV_MAIN_SSA="$(awk '/function .* \$pion_fn_main\(/ { p=1 } p { print } p && /^}/ { p=0 }' "$TMP_DIR/ib_bv_stack_gate.ssa")"
BV_VIEW_ALLOCS="$(printf '%s\n' "$BV_MAIN_SSA" | grep -c 'pion_alloc_uninit(w 24, w 4' || true)"
if [ "$BV_VIEW_ALLOCS" -ne 0 ]; then
  echo "FAIL: pure-callee BytesView loop regressed to heap view allocs (got $BV_VIEW_ALLOCS)" >&2
  exit 1
fi
BV_SCAN_SSA="$(awk '/function .* \$pion_fn_scan_pure_bytes\(/ { p=1 } p { print } p && /^}/ { p=0 }' "$TMP_DIR/ib_bv_stack_gate.ssa")"
if ! printf '%s\n' "$BV_SCAN_SSA" | grep -q '@wh_fast_'; then
  echo "FAIL: pure-callee TBytes loop lost while-BCE hoisting" >&2
  exit 1
fi

# t11/t12/t13: Mutex::update callback stealing Bytes via take_imm while BytesView is live
# must NOT allow stack-elided BytesView (must emit heap `$pion_alloc_uninit(w 24, w 4, ...)`).
wf > "$TMP_DIR/ib_mutex_update.pion" <<'EOF'
fn check_block_update(b : Bytes, m : Mutex[Int]) -> Int {
  let r = {
    let v = b.view(0, 4)
    m.update(fn(cur : Int) -> Int {
      let im = b.take_imm()
      cur + im.length()
    })
    let g = Bytes::new(64)
    g[0] = b'\x7F'
    v[0].to_int() * 1000 + g[0].to_int()
  }
  r
}
fn check_loop_update(b : Bytes, m : Mutex[Int]) -> Int {
  let mut acc = 0
  let mut i = 0
  while i < 1 {
    let v = b.view(0, 4)
    m.update(fn(cur : Int) -> Int {
      let im = b.take_imm()
      cur + im.length()
    })
    let g = Bytes::new(64)
    g[0] = b'\x55'
    acc = acc + v[0].to_int() * 1000 + g[0].to_int()
    i = i + 1
  }
  acc
}
struct CustomEqBox { buf : Bytes }
impl Eq for CustomEqBox {
  fn equal(a : CustomEqBox, b : CustomEqBox) -> Bool {
    let im = a.buf.take_imm()
    im.length() == b.buf.length()
  }
}
fn check_contains_custom_eq(b : Bytes, ks : Array[CustomEqBox]) -> Int {
  let r = {
    let v = b.view(0, 4)
    let hit = ks.contains(CustomEqBox::{ buf: Bytes::new(3) })
    let g = Bytes::new(64)
    g[0] = b'\x7F'
    v[0].to_int() * 1000 + g[0].to_int() + (if hit { 1 } else { 0 })
  }
  r
}
pub fn main(w : World) -> Int {
  let b1 = Bytes::new(64)
  b1[0] = b'\x2A'
  let m1 : Mutex[Int] = Mutex::new(0)
  let r1 = check_block_update(b1, m1)
  let b2 = Bytes::new(64)
  b2[0] = b'\x2B'
  let m2 : Mutex[Int] = Mutex::new(0)
  let r2 = check_loop_update(b2, m2)
  let b3 = Bytes::new(64)
  b3[0] = b'\x2C'
  let ks : Array[CustomEqBox] = [CustomEqBox::{ buf: b3 }]
  let r3 = check_contains_custom_eq(b3, ks)
  let m1v = m1.with_lock(fn(x : Int) -> Int { x })
  let m2v = m2.with_lock(fn(x : Int) -> Int { x })
  io_println(
    w,
    "T11:" + r1.to_string() + ":" + r2.to_string() + ":" + r3.to_string() + ":" + m1v.to_string() + ":" + m2v.to_string() + ":" + b1.length().to_string() + ":" + b2.length().to_string() + ":" + b3.length().to_string(),
  )
  0
}
EOF
EXP_T11="T11:42127:43085:44127:64:64:0:0:0"
"$PIONC" build -o "$TMP_DIR/ib_t11_dev" "$TMP_DIR/ib_mutex_update.pion"
GOT_T11_DEV="$("$TMP_DIR/ib_t11_dev")"
[ "$GOT_T11_DEV" = "$EXP_T11" ] || { echo "FAIL: ib_t11 dev: got $GOT_T11_DEV expected $EXP_T11" >&2; exit 1; }
"$PIONC" build --release --emit-ssa "$TMP_DIR/ib_t11_rel.ssa" -o "$TMP_DIR/ib_t11_rel" "$TMP_DIR/ib_mutex_update.pion"
GOT_T11_REL="$("$TMP_DIR/ib_t11_rel")"
[ "$GOT_T11_REL" = "$EXP_T11" ] || { echo "FAIL: ib_t11 rel: got $GOT_T11_REL expected $EXP_T11" >&2; exit 1; }
# Mutation-proof SSA gate: check_block_update, check_loop_update, and check_contains_custom_eq MUST heap-allocate BytesView
T11_BLK_SSA="$(awk '/function .* \$pion_fn_check_block_update\(/ { p=1 } p { print } p && /^}/ { p=0 }' "$TMP_DIR/ib_t11_rel.ssa")"
T11_BLK_ALLOCS="$(printf '%s\n' "$T11_BLK_SSA" | grep -c 'pion_alloc_uninit(w 24, w 4' || true)"
if [ "$T11_BLK_ALLOCS" -lt 1 ]; then
  echo "FAIL: check_block_update stack-elided BytesView across Mutex::update (expected >=1 heap view alloc, got $T11_BLK_ALLOCS)" >&2
  exit 1
fi
T11_LOOP_SSA="$(awk '/function .* \$pion_fn_check_loop_update\(/ { p=1 } p { print } p && /^}/ { p=0 }' "$TMP_DIR/ib_t11_rel.ssa")"
T11_LOOP_ALLOCS="$(printf '%s\n' "$T11_LOOP_SSA" | grep -c 'pion_alloc_uninit(w 24, w 4' || true)"
if [ "$T11_LOOP_ALLOCS" -lt 1 ]; then
  echo "FAIL: check_loop_update stack-elided BytesView across Mutex::update (expected >=1 heap view alloc, got $T11_LOOP_ALLOCS)" >&2
  exit 1
fi
T11_CONT_SSA="$(awk '/function .* \$pion_fn_check_contains_custom_eq\(/ { p=1 } p { print } p && /^}/ { p=0 }' "$TMP_DIR/ib_t11_rel.ssa")"
T11_CONT_ALLOCS="$(printf '%s\n' "$T11_CONT_SSA" | grep -c 'pion_alloc_uninit(w 24, w 4' || true)"
if [ "$T11_CONT_ALLOCS" -lt 1 ]; then
  echo "FAIL: check_contains_custom_eq stack-elided BytesView across custom-Eq Array::contains (expected >=1 heap view alloc, got $T11_CONT_ALLOCS)" >&2
  exit 1
fi
if command -v node >/dev/null 2>&1; then
  "$PIONC" build --target wasm32 --release -o "$TMP_DIR/ib_t11.wasm" "$TMP_DIR/ib_mutex_update.pion"
  GOT_T11_WASM="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/ib_t11.wasm")"
  [ "$GOT_T11_WASM" = "$EXP_T11" ] || { echo "FAIL: ib_t11 wasm32: got $GOT_T11_WASM expected $EXP_T11" >&2; exit 1; }
fi
echo "PASS: Issue #500 Phase 2 ImmBytes & ImmBytesView (Native dev+rel+MT+mmap+trap+xcall+deep+oob+bv_gate+t11_ssa + Wasm32)"

# Static immortal top-level ImmArray/ImmBytes + pure extern "C" init_consts elision (Native + Wasm32 --wasm-plugin)
wf > "$TMP_DIR/static_imm_ext.pion" <<'EOF'
let S_EMPTY : ImmArray[Int] = []
let S_NEW : ImmArray[String] = ImmArray::new()
let S_FROM : ImmArray[Int] = ImmArray::from_array([10, -20, 30])
let S_I1 : ImmArray[Int] = [1, 2, 3]
let S_I2 : ImmArray[Int] = [1, 2, 3]
let S_BYTES : ImmArray[Byte] = [b'\x00', b'\x2A', b'\xFF']
let S_DBL : ImmArray[Double] = [0.0, -0.0]
let S_FLT : ImmArray[Float] = [0.0f, -0.0f]
let S_STR : ImmArray[String] = ["hi", "pion", "中文"]
let S_IB0 : ImmBytes = ImmBytes::new()
let S_IB1 : ImmBytes = ImmBytes::from_string("pion")
let S_IB2 : ImmBytes = ImmBytes::from_string("你好")

fn make_init_cnt() -> Array[Int] {
  let a : Array[Int] = [77]
  a
}
let DYN_INIT_MARK : Array[Int] = make_init_cnt()

pub extern "C" fn pure_abi() -> Int { 42 }
pub extern "C" fn read_static() -> Int {
  let loc : ImmArray[Int] = [5, 6]
  let copy = S_FROM.to_array()
  copy[0] = 999
  let eq_ok = if S_I1 == S_I2 && !physical_equal(S_I1, S_I2) { 1 } else { 0 }
  let neg0_ok = if S_DBL[1].reinterpret_as_uint64() == 0x8000000000000000UL &&
    S_FLT[1].reinterpret_as_uint() == 0x80000000U { 1 } else { 0 }
  let ib_ok = if S_IB0.length() == 0 && S_IB1.to_string() == "pion" &&
    S_IB2.length() == 6 && S_IB1.as_view().subview(1, 3).to_string() == "io" { 1 } else { 0 }
  S_EMPTY.length() + S_NEW.length() + S_FROM[0] + S_FROM[1] + S_FROM[2] +
    S_BYTES[1].to_int() + S_STR[2].length() + loc[1] + eq_ok + neg0_ok + ib_ok +
    DYN_INIT_MARK[0]
}
pub fn main(w : World) -> Int {
  let acc = AtomicInt::new(0)
  scope(w, fn(s : Scope) -> Unit {
    let mut t = 0
    while t < 4 {
      spawn(s, fn() -> Unit {
        let _ = acc.fetch_add(S_FROM[2] + S_STR[1].length() + S_IB1.length())
      })
      t = t + 1
    }
  })
  io_println(w, "SIMM:" + unsafe { pure_abi() }.to_string() + ":" + unsafe { read_static() }.to_string() + ":" + acc.load().to_string())
  0
}
EOF
EXP_SIMM="SIMM:42:154:152"
"$PIONC" build -o "$TMP_DIR/static_imm_dev" "$TMP_DIR/static_imm_ext.pion"
GOT_SIMM_DEV="$("$TMP_DIR/static_imm_dev")"
[ "$GOT_SIMM_DEV" = "$EXP_SIMM" ] || { echo "FAIL: static_imm dev: got $GOT_SIMM_DEV expected $EXP_SIMM" >&2; exit 1; }
"$PIONC" build --release --emit-ssa "$TMP_DIR/static_imm_rel.ssa" -o "$TMP_DIR/static_imm_rel" "$TMP_DIR/static_imm_ext.pion"
GOT_SIMM_REL="$("$TMP_DIR/static_imm_rel")"
[ "$GOT_SIMM_REL" = "$EXP_SIMM" ] || { echo "FAIL: static_imm rel: got $GOT_SIMM_REL expected $EXP_SIMM" >&2; exit 1; }
PURE_ABI_SSA="$(awk '/export function w \$pure_abi\(/ { p=1 } p { print } p && /^}/ { p=0 }' "$TMP_DIR/static_imm_rel.ssa")"
if printf '%s\n' "$PURE_ABI_SSA" | grep -q 'init_consts'; then
  echo "FAIL: pure_abi must omit init_consts prologue" >&2
  exit 1
fi
if command -v node >/dev/null 2>&1; then
  "$PIONC" build --target wasm32 --wasm-plugin --release -o "$TMP_DIR/static_imm_plug.wasm" "$TMP_DIR/static_imm_ext.pion"
  GOT_SIMM_WASM="$(node -e '
    const fs = require("fs");
    const mod = new WebAssembly.Module(fs.readFileSync(process.argv[1]));
    if (WebAssembly.Module.imports(mod).length !== 0) throw new Error("expected 0 imports");
    const inst = new WebAssembly.Instance(mod, {});
    console.log(inst.exports.pure_abi() + ":" + inst.exports.read_static());
  ' "$TMP_DIR/static_imm_plug.wasm")"
  [ "$GOT_SIMM_WASM" = "42:154" ] || { echo "FAIL: static_imm wasm plugin: got $GOT_SIMM_WASM expected 42:154" >&2; exit 1; }
fi
echo "PASS: static immortal ImmArray/ImmBytes + pure extern C init_consts elision (Native dev+rel+MT+SSA + Wasm32 0-import)"

}

value_cases() {
  array_cases
  bytes_cases
}

e2e_pair value_cases package_cases
echo "=== ALL J3 ImmArray E2E CHECKS PASSED ==="
