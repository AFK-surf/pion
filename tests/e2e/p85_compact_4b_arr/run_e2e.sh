#!/usr/bin/env sh
# P85 E2E: Compact 4-byte Array/FixedArray for Int, UInt, Char
#          (Native dev + release + SSA audit + RSS + ASan/LSan + Wasm32 Node & Web).
set -eu

ROOT_DIR="$(CDPATH= cd -- "$(dirname "$0")/../../.." && pwd)"
PIONC="${1:-$ROOT_DIR/out/pionc_linux}"
if [ ! -x "$PIONC" ] && [ -x "$ROOT_DIR/out/pionc2" ]; then
  PIONC="$ROOT_DIR/out/pionc2"
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"
mkdir -p "$PION_CACHE_DIR"

echo "=== P85 E2E: Compact 4B Array/FixedArray[Int | UInt | Char] ==="

cat > "$TMP_DIR/main.pion" <<'EOF'
fn generic_first_last[T](xs : Array[T]) -> (T, T) {
  (xs[0], xs[xs.length() - 1])
}

fn generic_push_pop[T](xs : Array[T], v : T) -> Option[T] {
  xs.push(v)
  xs.pop()
}

fn unroll_fill_i32(a : Array[Int], v : Int) -> Int {
  let mut i = 0
  let n = a.length()
  while i < n {
    a[i] = v
    i += 1
  }
  a[0] + a[n - 1]
}

fn unroll_fill_u32(a : FixedArray[UInt], v : UInt) -> UInt {
  let mut i = 0
  let n = a.length()
  while i < n {
    a[i] = v
    i += 1
  }
  a[0] ^ a[n - 1]
}

fn unroll_fill_char(a : Array[Char], c : Char) -> Int {
  let mut i = 0
  let n = a.length()
  while i < n {
    a[i] = c
    i += 1
  }
  a[0].to_int() + a[n - 1].to_int()
}

fn test_int_arrays() -> String {
  let imin = -2147483647 - 1
  let imax = 2147483647
  let lit : Array[Int] = [imin, -1, 0, 42, imax]
  // Adjacent elements must not clobber each other
  lit[1] = -999
  lit[2] += 7
  lit[3] = lit[3] + 1
  let adj = "\{lit[0]},\{lit[1]},\{lit[2]},\{lit[3]},\{lit[4]}"

  let a : Array[Int] = Array::make(4, -5)
  a.push(imin)
  a.push(imax)
  a.push(-1)
  a.push(0)
  // Trigger growth past initial capacity
  let mut k = 0
  while k < 16 {
    a.push(-k - 10)
    k += 1
  }
  let popped = a.pop().unwrap_or(0)
  let gp = generic_push_pop(a, imin).unwrap_or(0)
  let fl = generic_first_last(a)

  let s : Array[Int] = [imax, -1, imin, 42, 0, -100, 100]
  s.sort()
  let sorted = "\{s[0]},\{s[1]},\{s[2]},\{s[3]},\{s[4]},\{s[5]},\{s[6]}"
  s.reverse()
  let rev0 = s[0]
  let rev6 = s[6]
  s.swap(0, 6)
  let has_min = s.contains(imin)
  let has_no = s.contains(123456)

  let fa : FixedArray[Int] = FixedArray::makei(6, fn(i : Int) -> Int { i * -10 - 1 })
  let fb = fa.copy()
  fb.blit_to(fb, 3, 2, 0)
  let fc = fa.copy()
  fc.blit_to(fc, 3, 0, 2)
  let fd : FixedArray[Int] = FixedArray::make(5, 1)
  fd.fill(0)
  let fd0 = fd[4]
  fd.fill(-77)
  let fd1 = fd[3]

  let u : Array[Int] = Array::make(19, 0)
  let usum = unroll_fill_i32(u, -12345)

  let m : Map[Int, Int] = Map::new()
  m.set(imin, 1)
  m.set(-1, 2)
  m.set(0, 3)
  m.set(imax, 4)
  let ks = m.keys()
  ks.sort()
  let mkeys = "\{ks.length()}:\{ks[0]},\{ks[1]},\{ks[2]},\{ks[3]}"

  "i32:\{adj}|\{popped},\{gp},\{fl.0},\{fl.1}|\{sorted}|\{rev0},\{rev6},\{s[0]},\{has_min},\{has_no}|\{fb[0]},\{fb[2]},\{fc[2]},\{fc[4]},\{fd0},\{fd1}|\{usum},\{u[17]}|\{mkeys}"
}

fn test_uint_arrays() -> String {
  let umax : UInt = 0xFFFFFFFFU
  let uhi : UInt = 0x80000000U
  let lit : Array[UInt] = [0U, 1U, uhi, umax]
  lit[1] = 0xDEADBEEFU
  lit[2] = lit[2] + 1U
  let adj = "\{lit[0]},\{lit[1]},\{lit[2]},\{lit[3]}"

  let a : Array[UInt] = Array::make(3, uhi)
  let mut k = 0
  while k < 12 {
    a.push(umax - k.to_uint())
    k += 1
  }
  let popped = a.pop().unwrap_or(0U)
  let gp = generic_push_pop(a, umax).unwrap_or(0U)
  let fl = generic_first_last(a)
  let has_hi = a.contains(uhi)
  let has_no = a.contains(12345U)
  let cp = a.copy()
  cp.reverse()
  cp.swap(0, 1)

  let fa : FixedArray[UInt] = FixedArray::makei(6, fn(i : Int) -> UInt { uhi + i.to_uint() })
  let fb = fa.copy()
  fb.blit_to(fb, 3, 2, 0)
  let fc = fa.copy()
  fc.blit_to(fc, 3, 0, 2)
  let fd : FixedArray[UInt] = FixedArray::make(19, 0U)
  let ux = unroll_fill_u32(fd, 0xCAFEBABEU)
  fd.fill(0U)
  let f0 = fd[18]
  fd.fill(umax)
  let f1 = fd[17]

  let m : Map[UInt, Int] = Map::new()
  m.set(0U, 1)
  m.set(uhi, 2)
  m.set(umax, 3)
  let ks = m.keys()
  let mut ksum : UInt64 = 0UL
  for kv in ks {
    ksum = ksum + kv.to_uint64()
  }

  "u32:\{adj}|\{popped},\{gp},\{fl.0},\{fl.1},\{has_hi},\{has_no},\{cp[0]},\{cp[1]}|\{fb[0]},\{fb[2]},\{fc[2]},\{fc[4]}|\{ux},\{f0},\{f1}|\{ks.length()}:\{ksum}"
}

fn test_char_arrays() -> String {
  let rocket : Char = '🚀'
  let zh : Char = '中'
  let lit : Array[Char] = ['a', rocket, zh, 'Z']
  lit[0] = '!'
  let adj = "\{lit[0].to_int()},\{lit[1].to_int()},\{lit[2].to_int()},\{lit[3].to_int()}"

  let a : Array[Char] = Array::make(3, rocket)
  let mut k = 0
  while k < 10 {
    a.push(zh)
    k += 1
  }
  let popped = a.pop().unwrap_or('x')
  let gp = generic_push_pop(a, rocket).unwrap_or('x')
  let fl = generic_first_last(a)
  let has_r = a.contains(rocket)
  let has_x = a.contains('x')
  let cp = a.copy()
  cp.reverse()
  cp.swap(0, 1)

  let fa : FixedArray[Char] = FixedArray::make(4, zh)
  fa[0] = 'A'
  fa[1] = rocket
  let fb = fa.copy()
  fb.blit_to(fb, 2, 0, 2)

  let u : Array[Char] = Array::make(19, 'a')
  let usum = unroll_fill_char(u, rocket)

  let m : Map[Char, Int] = Map::new()
  m.set('a', 1)
  m.set(zh, 2)
  m.set(rocket, 3)
  let ks = m.keys()
  let mut csum = 0
  for ck in ks {
    csum += ck.to_int()
  }

  "chr:\{adj}|\{popped.to_int()},\{gp.to_int()},\{fl.0.to_int()},\{fl.1.to_int()},\{has_r},\{has_x},\{cp[0].to_int()},\{cp[1].to_int()}|\{fb[2].to_int()},\{fb[3].to_int()}|\{usum},\{u[17].to_int()}|\{ks.length()}:\{csum}"
}

pub fn main(world : World) -> Int {
  io_println(world, test_int_arrays())
  io_println(world, test_uint_arrays())
  io_println(world, test_char_arrays())
  0
}
EOF

EXPECTED="$(cat <<'EOF'
i32:-2147483648,-999,7,43,2147483647|-25,-2147483648,-5,-24|-2147483648,-100,-1,0,42,100,2147483647|2147483647,-2147483648,-2147483648,true,false|-21,-41,-1,-21,0,-77|-24690,-12345|4:-2147483648,-1,0,2147483647
u32:0,3735928559,2147483649,4294967295|4294967284,4294967295,2147483648,4294967285,true,false,4294967286,4294967285|2147483650,2147483652,2147483648,2147483650|0,0,4294967295|3:6442450943
chr:33,128640,20013,90|20013,128640,128640,20013,true,false,20013,20013|65,128640|257280,128640|3:148750
EOF
)"

# 1. Native release + dev
"$PIONC" build --release -o "$TMP_DIR/p85_rel" "$TMP_DIR/main.pion"
OUT_REL="$("$TMP_DIR/p85_rel")"
if [ "$OUT_REL" != "$EXPECTED" ]; then
  echo "FAIL: native release mismatch" >&2
  echo "--- expected ---" >&2; printf '%s\n' "$EXPECTED" >&2
  echo "--- got ---" >&2; printf '%s\n' "$OUT_REL" >&2
  exit 1
fi
echo "1a. Native release -> OK"

"$PIONC" build -o "$TMP_DIR/p85_dev" "$TMP_DIR/main.pion"
OUT_DEV="$("$TMP_DIR/p85_dev")"
if [ "$OUT_DEV" != "$EXPECTED" ]; then
  echo "FAIL: native dev mismatch" >&2
  exit 1
fi
echo "1b. Native dev -> OK"

# 2. SSA audit: unroll4 uses storew (never stores) + shl 2 / shr 2
"$PIONC" build --release --emit-ssa "$TMP_DIR/p85.ssa" "$TMP_DIR/main.pion"
python3 -S - "$TMP_DIR/p85.ssa" <<'SSA_AUDIT'
import sys, re
ssa = open(sys.argv[1]).read()
def fn_body(name):
    m = re.search(rf'function [^\n]*\${name}\([^)]*\) \{{(.*?)\n\}}', ssa, re.S)
    assert m, f"missing function {name}"
    return m.group(1)

for fn in ("pion_fn_unroll_fill_i32", "pion_fn_unroll_fill_u32", "pion_fn_unroll_fill_char"):
    body = fn_body(fn)
    assert "storew " in body, f"{fn} missing storew"
    assert "stores " not in body, f"{fn} unexpectedly uses stores (float store on 4B int!)"
    assert not re.search(r"=l shl [^\n]+, 3\b", body), f"{fn} unexpectedly uses shl 3"
    assert not re.search(r"=l shr [^\n]+, 3\b", body), f"{fn} unexpectedly uses shr 3"
print("2. SSA audit (unroll_fill i32/u32/char = storew, no stores, no shl3/shr3) -> OK")
SSA_AUDIT

# 3. Compact 4B RSS proof: Array::make(4_000_000, 0) = 16 MB data (< 28 MB RSS)
cat > "$TMP_DIR/rss.pion" <<'EOF'
pub fn main(world : World) -> Int {
  let a : Array[Int] = Array::make(4_000_000, 0)
  a[0] = -1
  a[3_999_999] = 5
  let sum = a[0] + a[3_999_999]
  io_println(world, sum.to_string())
  0
}
EOF
"$PIONC" build --release -o "$TMP_DIR/p85_rss" "$TMP_DIR/rss.pion"
python3 -S - "$TMP_DIR/p85_rss" <<'RSS_CHK'
import resource, subprocess, sys
out = subprocess.check_output([sys.argv[1]], text=True).strip()
assert out == "4", f"expected 4, got {out!r}"
ru = resource.getrusage(resource.RUSAGE_CHILDREN)
rss_kb = ru.ru_maxrss // 1024 if sys.platform == "darwin" else ru.ru_maxrss
assert rss_kb <= 28672, f"Array[Int](4M) RSS {rss_kb} KB > 28672 KB (expected compact 4B = ~16MB)"
print(f"3. Compact 4B Array::make(4M, 0) RSS={rss_kb} KB (<= 28672 KB) -> OK")
RSS_CHK

# 4. Native ASan/LSan (0 leaks, 0 memory errors)
CC_BIN="${CC:-cc}"
if "$CC_BIN" -fsanitize=address -x c - -o "$TMP_DIR/asan_probe" <<'EOF' >/dev/null 2>&1
int main(void) { return 0; }
EOF
then
  "$PIONC" build --release --emit-asm "$TMP_DIR/p85.s" "$TMP_DIR/main.pion"
  CC="$CC_BIN" sh "$ROOT_DIR/scripts/san-rt.sh" address "$TMP_DIR/libpionrt_asan.a"
  "$CC_BIN" -fsanitize=address -g -O1 "$TMP_DIR/p85.s" "$TMP_DIR/libpionrt_asan.a" -lm -lpthread -o "$TMP_DIR/p85_asan"
  OUT_ASAN="$("$TMP_DIR/p85_asan")"
  if [ "$OUT_ASAN" != "$EXPECTED" ]; then
    echo "FAIL: ASan output mismatch" >&2
    exit 1
  fi
  echo "4. Native ASan/LSan (0 leaks) -> OK"
else
  echo "4. Native ASan/LSan -> SKIP (cc lacks -fsanitize=address)"
fi

# 5. Wasm32 (Node runtime + Web runtime)
if command -v node >/dev/null 2>&1; then
  "$PIONC" build --release --target wasm32 -o "$TMP_DIR/p85.wasm" "$TMP_DIR/main.pion"
  OUT_WASM_NODE="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/p85.wasm")"
  if [ "$OUT_WASM_NODE" != "$EXPECTED" ]; then
    echo "FAIL: Wasm32 Node output mismatch" >&2
    echo "--- expected ---" >&2; printf '%s\n' "$EXPECTED" >&2
    echo "--- got ---" >&2; printf '%s\n' "$OUT_WASM_NODE" >&2
    exit 1
  fi
  OUT_WASM_WEB="$(node --input-type=module -e '
    import fs from "node:fs";
    import { pathToFileURL } from "node:url";
    const { createPionRuntime } = await import(pathToFileURL(process.argv[2]).href);
    const out = [];
    const rt = createPionRuntime({ print: (s) => out.push(s), println: (s) => out.push(s + "\n") });
    const bytes = fs.readFileSync(process.argv[1]);
    const { instance } = await WebAssembly.instantiate(bytes, rt.imports);
    rt.bindExports(instance.exports);
    const rc = instance.exports.main(0, 0n);
    if ((rc | 0) !== 0) process.exit(1);
    process.stdout.write(out.join("").replace(/\n$/, ""));
  ' "$TMP_DIR/p85.wasm" "$ROOT_DIR/runtime/pion_wasm_rt_web.mjs")"
  if [ "$OUT_WASM_WEB" != "$EXPECTED" ]; then
    echo "FAIL: Wasm32 Web output mismatch" >&2
    echo "--- expected ---" >&2; printf '%s\n' "$EXPECTED" >&2
    echo "--- got ---" >&2; printf '%s\n' "$OUT_WASM_WEB" >&2
    exit 1
  fi
  echo "5. Wasm32 (Node + Web runtimes) -> OK"
else
  echo "5. Wasm32 -> SKIP (no node)"
fi

# 6. Array::remove / Array::insert / {Array,FixedArray,ImmArray}::index_of + ImmArray::contains
#    across 1B (Byte/Bool), 4B (Int/Float), 8B (Int64/Double), RC (String + self-alias),
#    wide flat-POD val struct, generics, custom impl Eq, ASan/LSan, Wasm32, and OOB trap parity.
cat > "$TMP_DIR/arr_ops.pion" <<'EOF'
#derive(Eq)
val struct Wide {
  a : Int64
  b : Int64
  c : Int64
}

struct ModKey {
  v : Int
}

impl Eq for ModKey {
  fn equal(self : ModKey, other : ModKey) -> Bool {
    (self.v % 10) == (other.v % 10)
  }
}

fn gen_insert_remove[T](xs : Array[T], idx : Int, v : T) -> T {
  xs.insert(idx, v)
  xs.remove(idx)
}

fn gen_index_of[T](xs : Array[T], v : T) -> Option[Int] {
  xs.index_of(v)
}

fn opt_str(o : Option[Int]) -> String {
  match o {
    Some(i) => "S(\{i})"
    None => "N"
  }
}

pub fn main(world : World) -> Int {
  // 1B Byte/Bool
  let bs : Array[Byte] = [b'a', b'c', b'e']
  bs.insert(1, b'b')
  bs.insert(3, b'd')
  bs.insert(5, b'f')
  bs.insert(0, b'0')
  let r0 = bs.remove(0)
  let r2 = bs.remove(2)
  let rlast = bs.remove(bs.length() - 1)
  let b_iof = opt_str(bs.index_of(b'd')) + "," + opt_str(bs.index_of(b'z'))

  // 4B Int + empty-array inference
  let inf = []
  inf.insert(0, 20)
  inf.insert(0, 10)
  inf.insert(2, 30)
  inf.insert(1, 15)
  let rem15 = inf.remove(1)
  let i_iof = opt_str(inf.index_of(30)) + "," + opt_str(inf.index_of(99))
  let mut isum = 0
  for x in inf { isum = isum * 100 + x }

  // 4B Float + 8B Double
  let fs : Array[Float] = [1.5f, 3.5f]
  fs.insert(1, 2.5f)
  let rf = fs.remove(1)
  let f_iof = opt_str(fs.index_of(3.5f))

  // RC String + self-alias + generic _ZO/_ZD + grow past initial cap
  let ss : Array[String] = []
  let mut k = 0
  while k < 10 {
    ss.insert(0, "s" + k.to_string())
    k += 1
  }
  ss.insert(0, ss[0])
  let dup0 = ss.remove(0)
  let mid_s = ss.remove(5)
  let gen_s = gen_insert_remove(ss, 2, "gen_tmp")
  let s_iof = opt_str(gen_index_of(ss, "s0")) + "," + opt_str(ss.index_of("missing"))

  // Wide flat-POD val struct (24B stride) + growth
  let ws : Array[Wide] = []
  let mut wi = 0L
  while wi < 6L {
    ws.insert(0, Wide::{ a: wi, b: wi * 10L, c: wi * 100L })
    wi += 1L
  }
  ws.insert(3, Wide::{ a: 99L, b: 990L, c: 9900L })
  let w_rem = ws.remove(3)
  let w_head = ws.remove(0)
  let w_iof = opt_str(ws.index_of(Wide::{ a: 2L, b: 20L, c: 200L }))

  // Custom impl Eq
  let mk : Array[ModKey] = [ModKey::{ v: 11 }, ModKey::{ v: 22 }, ModKey::{ v: 33 }]
  let mk_iof = opt_str(mk.index_of(ModKey::{ v: 92 })) + "," + opt_str(mk.index_of(ModKey::{ v: 7 }))

  // FixedArray::index_of + ImmArray::contains & ImmArray::index_of
  let fa : FixedArray[Int] = [4, 8, 12, 8]
  let ia : ImmArray[String] = ["alpha", "beta", "gamma"]
  let fa_iof = opt_str(fa.index_of(8)) + "," + opt_str(fa.index_of(5))
  let ia_res = ia.contains("beta").to_string() + "," + ia.contains("delta").to_string() + "," +
    opt_str(ia.index_of("gamma")) + "," + opt_str(ia.index_of("delta"))

  io_println(world, "1b:\{r0.to_int()},\{r2.to_int()},\{rlast.to_int()},\{bs.length()},\{b_iof}")
  io_println(world, "4b:\{rem15},\{isum},\{i_iof}|\{rf.to_int()},\{f_iof}")
  io_println(world, "rc:\{dup0},\{mid_s},\{gen_s},\{ss.length()},\{s_iof}")
  io_println(world, "flat:\{w_rem.a},\{w_rem.c},\{w_head.a},\{ws.length()},\{w_iof}")
  io_println(world, "eq:\{mk_iof}|fa:\{fa_iof}|ia:\{ia_res}")
  0
}
EOF
EXP_OPS="$(cat <<'EOF'
1b:48,99,102,4,S(2),N
4b:15,102030,S(2),N|2,S(1)
rc:s9,s4,gen_tmp,9,S(8),N
flat:99,9900,5,5,S(2)
eq:S(1),N|fa:S(1),N|ia:true,false,S(2),N
EOF
)"
"$PIONC" build --release -o "$TMP_DIR/arr_ops_rel" "$TMP_DIR/arr_ops.pion"
OUT_OPS_REL="$("$TMP_DIR/arr_ops_rel")"
if [ "$OUT_OPS_REL" != "$EXP_OPS" ]; then
  echo "FAIL: arr_ops native release mismatch" >&2
  echo "--- expected ---" >&2; printf '%s\n' "$EXP_OPS" >&2
  echo "--- got ---" >&2; printf '%s\n' "$OUT_OPS_REL" >&2
  exit 1
fi
"$PIONC" build -o "$TMP_DIR/arr_ops_dev" "$TMP_DIR/arr_ops.pion"
OUT_OPS_DEV="$("$TMP_DIR/arr_ops_dev")"
if [ "$OUT_OPS_DEV" != "$EXP_OPS" ]; then
  echo "FAIL: arr_ops native dev mismatch" >&2
  exit 1
fi
if [ -f "$TMP_DIR/libpionrt_asan.a" ]; then
  "$PIONC" build --release --emit-asm "$TMP_DIR/arr_ops.s" "$TMP_DIR/arr_ops.pion"
  "$CC_BIN" -fsanitize=address -g -O1 "$TMP_DIR/arr_ops.s" "$TMP_DIR/libpionrt_asan.a" -lm -lpthread -o "$TMP_DIR/arr_ops_asan"
  OUT_OPS_ASAN="$("$TMP_DIR/arr_ops_asan")"
  if [ "$OUT_OPS_ASAN" != "$EXP_OPS" ]; then
    echo "FAIL: arr_ops ASan mismatch" >&2
    exit 1
  fi
fi
if command -v node >/dev/null 2>&1; then
  "$PIONC" build --release --target wasm32 -o "$TMP_DIR/arr_ops.wasm" "$TMP_DIR/arr_ops.pion"
  OUT_OPS_WASM="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/arr_ops.wasm")"
  if [ "$OUT_OPS_WASM" != "$EXP_OPS" ]; then
    echo "FAIL: arr_ops Wasm32 mismatch: $OUT_OPS_WASM" >&2
    exit 1
  fi
fi

# 7. OOB trap parity (remove(-1), remove(len), insert(-1, v), insert(len+1, v))
for CASE in "rem_neg" "rem_eq" "ins_neg" "ins_gt"; do
  case "$CASE" in
    rem_neg) BODY='let a = [1, 2]; let _ = a.remove(-1)'; EXP_IDX='-1' ;;
    rem_eq)  BODY='let a = [1, 2]; let _ = a.remove(2)';  EXP_IDX='2' ;;
    ins_neg) BODY='let a = [1, 2]; a.insert(-1, 9)';      EXP_IDX='-1' ;;
    ins_gt)  BODY='let a = [1, 2]; a.insert(3, 9)';       EXP_IDX='3' ;;
  esac
  printf 'pub fn main() -> Int { %s; 0 }\n' "$BODY" > "$TMP_DIR/oob_${CASE}.pion"
  "$PIONC" build --release -o "$TMP_DIR/oob_${CASE}" "$TMP_DIR/oob_${CASE}.pion"
  if "$TMP_DIR/oob_${CASE}" >"$TMP_DIR/oob_${CASE}.nat.out" 2>"$TMP_DIR/oob_${CASE}.nat.err"; then
    echo "FAIL: native OOB case $CASE did not trap" >&2
    exit 1
  fi
  NAT_ERR="$(cat "$TMP_DIR/oob_${CASE}.nat.err")"
  case "$NAT_ERR" in
    *"index ${EXP_IDX} out of bounds (len 2)"*) ;;
    *)
      echo "FAIL: native OOB case $CASE unexpected stderr: $NAT_ERR" >&2
      exit 1
      ;;
  esac
  if command -v node >/dev/null 2>&1; then
    "$PIONC" build --release --target wasm32 -o "$TMP_DIR/oob_${CASE}.wasm" "$TMP_DIR/oob_${CASE}.pion"
    if node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/oob_${CASE}.wasm" >"$TMP_DIR/oob_${CASE}.wasm.out" 2>"$TMP_DIR/oob_${CASE}.wasm.err"; then
      echo "FAIL: wasm32 OOB case $CASE did not trap" >&2
      exit 1
    fi
    WASM_ERR="$(cat "$TMP_DIR/oob_${CASE}.wasm.err")"
    case "$WASM_ERR" in
      *"index out of bounds: idx=${EXP_IDX}, len=2"*) ;;
      *)
        echo "FAIL: wasm32 OOB case $CASE unexpected stderr: $WASM_ERR" >&2
        exit 1
        ;;
    esac
  fi
done
echo "6-7. Array remove/insert/index_of (1B/4B/8B/RC/flat/Eq/Imm/Fixed + ASan + Wasm32 + 4x OOB traps) -> OK"

# 8. Integer Array.sort (unit-local QBE introsort, `Int` 4B / `Int64` 8B): six shapes
#    (random with equal keys, sorted, reversed, all equal, organ pipe, sawtooth) at
#    sizes 0..40 then n * 3 + 7 up to 5000, in order + same multiset, Native + Wasm32;
#    then the emitted helpers against libc qsort, element for element, with the
#    heapsort fallback forced too (depth budget 0).
cat > "$TMP_DIR/sort.pion" <<'EOF'
fn shape_val(shape : Int, i : Int, n : Int, x : Int64) -> Int64 {
  if shape == 0 {
    if (i & 7) == 0 { x >> 1 } else { (x >> 50) - 4096L }
  } else if shape == 1 {
    i.to_int64()
  } else if shape == 2 {
    (n - i).to_int64()
  } else if shape == 3 {
    7L
  } else if shape == 4 {
    if i < n / 2 { i.to_int64() } else { (n - i).to_int64() }
  } else {
    (i % 17).to_int64()
  }
}

// Sorts Array[Int64] and Array[Int] of six shapes at sizes 0..40 then n * 3 + 7
// up to 5000 and checks order plus multiset (sum, xor); returns the number checked.
fn check_sorts() -> Int {
  let mut checked = 0
  let mut shape = 0
  while shape < 6 {
    let mut n = 0
    while n <= 5000 {
      let a : Array[Int64] = []
      let b : Array[Int] = []
      let mut x = -7046029254386353131L + shape.to_int64()
      let mut sum = 0L
      let mut xr = 0L
      let mut sum4 = 0L
      let mut xr4 = 0
      let mut i = 0
      while i < n {
        x = x * 6364136223846793005L + 1442695040888963407L
        let v = shape_val(shape, i, n, x)
        a.push(v)
        let v4 = v.to_int()
        b.push(v4)
        sum = sum + v
        xr = xr ^ v
        sum4 = sum4 + v4.to_int64()
        xr4 = xr4 ^ v4
        i = i + 1
      }
      a.sort()
      b.sort()
      let mut s2 = 0L
      let mut x2 = 0L
      let mut s4 = 0L
      let mut x4 = 0
      let mut j = 0
      while j < n {
        if j > 0 && a[j - 1] > a[j] { panic("Int64 order shape=\{shape} n=\{n} j=\{j}") }
        if j > 0 && b[j - 1] > b[j] { panic("Int order shape=\{shape} n=\{n} j=\{j}") }
        s2 = s2 + a[j]
        x2 = x2 ^ a[j]
        s4 = s4 + b[j].to_int64()
        x4 = x4 ^ b[j]
        j = j + 1
      }
      if s2 != sum || x2 != xr { panic("Int64 multiset shape=\{shape} n=\{n}") }
      if s4 != sum4 || x4 != xr4 { panic("Int multiset shape=\{shape} n=\{n}") }
      checked = checked + 2
      n = if n < 40 { n + 1 } else { n * 3 + 7 }
    }
    shape = shape + 1
  }
  checked
}

pub fn main(world : World) -> Int {
  let lo = -2147483647 - 1
  let e : Array[Int] = [2147483647, lo, 0, -1, lo, 5]
  e.sort()
  let l : Array[Int64] = [9223372036854775807L, -9223372036854775807L - 1L, 0L, -1L]
  l.sort()
  io_println(world, "sort:\{check_sorts()}|\{e[0]},\{e[1]},\{e[2]},\{e[5]}|\{l[0]},\{l[3]}")
  0
}
EOF
EXP_SORT='sort:540|-2147483648,-2147483648,-1,2147483647|-9223372036854775808,9223372036854775807'
"$PIONC" build --release -o "$TMP_DIR/sort_rel" "$TMP_DIR/sort.pion"
OUT_SORT="$("$TMP_DIR/sort_rel")"
if [ "$OUT_SORT" != "$EXP_SORT" ]; then
  echo "FAIL: sort native mismatch: $OUT_SORT" >&2
  exit 1
fi
if command -v node >/dev/null 2>&1; then
  "$PIONC" build --release --target wasm32 -o "$TMP_DIR/sort.wasm" "$TMP_DIR/sort.pion"
  OUT_SORT_WASM="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/sort.wasm")"
  if [ "$OUT_SORT_WASM" != "$EXP_SORT" ]; then
    echo "FAIL: sort Wasm32 mismatch: $OUT_SORT_WASM" >&2
    exit 1
  fi
fi
# The runtime ABI entry stays reachable by an explicit extern "C" declaration:
# a --wasm-plugin calling it materializes the on-demand Wasm32 template (no imports).
if command -v node >/dev/null 2>&1; then
  cat > "$TMP_DIR/sort_plug.pion" <<'EOF'
extern "C" fn direct_sort(a : Ptr) -> Unit = "pion_arr_sort_int"

// A `PionArray` header (`len`, `cap`, `elem_is_obj`, `elem_stride`, `data`)
// over `n` slots of `stride` bytes, filled with a scrambled sequence.
fn fake_arr(n : Int, stride : Int) -> Ptr {
  let h = unsafe { ptr_alloc(32L) }
  let d = unsafe { ptr_alloc((n * stride).to_int64()) }
  unsafe { ptr_write_i64(h, 0L, n.to_int64()) }
  unsafe { ptr_write_i64(h, 8L, n.to_int64()) }
  unsafe { ptr_write_i32(h, 16L, 0) }
  unsafe { ptr_write_i32(h, 20L, stride) }
  unsafe { ptr_write_ptr(h, 24L, d) }
  let mut i = 0
  while i < n {
    let v = (n - i) * 37 % 101 - 50
    let off = (i * stride).to_int64()
    if stride == 8 {
      unsafe { ptr_write_i64(d, off, v.to_int64()) }
    } else if stride == 4 {
      unsafe { ptr_write_i32(d, off, v) }
    } else {
      unsafe { ptr_write_u8(d, off, v + 50) }
    }
    i = i + 1
  }
  if stride == 1 {
    // unsigned byte order past 127
    unsafe { ptr_write_u8(d, 7L, 255) }
    unsafe { ptr_write_u8(d, 11L, 128) }
  }
  h
}

// Sorts 8-, 4- and 1-byte arrays through the runtime ABI entry and returns
// how many adjacent pairs are out of order (0) times 1000 plus a checksum.
pub extern "C" fn plug_sort() -> Int64 = "plug_sort" {
  let mut bad = 0
  let mut sum = 0L
  for stride in [8, 4, 1] {
    let n = 300
    let h = fake_arr(n, stride)
    unsafe { direct_sort(h) }
    let d = unsafe { ptr_read_ptr(h, 24L) }
    let mut i = 0
    let mut prev = -1000000L
    while i < n {
      let off = (i * stride).to_int64()
      let v = if stride == 8 {
        unsafe { ptr_read_i64(d, off) }
      } else if stride == 4 {
        unsafe { ptr_read_i32(d, off) }.to_int64()
      } else {
        unsafe { ptr_read_u8(d, off) }.to_int64()
      }
      if v < prev { bad = bad + 1 }
      prev = v
      sum = sum + v * (i + 1).to_int64()
      i = i + 1
    }
    unsafe { ptr_free(d) }
    unsafe { ptr_free(h) }
  }
  bad.to_int64() * 1000000000L + sum
}
EOF
  "$PIONC" build --release --target wasm32 --wasm-plugin --no-main -o "$TMP_DIR/sort_plug.wasm" "$TMP_DIR/sort_plug.pion"
  OUT_PLUG="$(node -e '
const m = new WebAssembly.Module(require("fs").readFileSync(process.argv[1]));
const imps = WebAssembly.Module.imports(m).map((x) => x.module + "." + x.name);
console.log(JSON.stringify(imps) + " " + new WebAssembly.Instance(m, {}).exports.plug_sort());
' "$TMP_DIR/sort_plug.wasm")"
  if [ "$OUT_PLUG" != "[] 4624766" ]; then
    echo "FAIL: extern pion_arr_sort_int Wasm32 plugin: $OUT_PLUG" >&2
    exit 1
  fi
fi
cat > "$TMP_DIR/sort_probe.pion" <<'EOF'
pub extern "C" fn sort_probe(a : Array[Int], b : Array[Int64]) -> Unit = "sort_probe" {
  a.sort()
  b.sort()
}
EOF
"$PIONC" build --no-main --release --emit-ssa "$TMP_DIR/sort_probe.ssa" "$TMP_DIR/sort_probe.pion" >/dev/null
sed -e 's/\$[A-Za-z0-9_]*_isort\([48]\)_run(/$t_isort\1_run(/g' \
  -e 's/^function \$t_isort\([48]\)_run(/export function $t_isort\1_run(/' \
  "$TMP_DIR/sort_probe.ssa" > "$TMP_DIR/sort_probe_x.ssa"
"${PION_QBE:-$ROOT_DIR/out/qbe}" -o "$TMP_DIR/sort_probe.s" "$TMP_DIR/sort_probe_x.ssa"
cat > "$TMP_DIR/sort_harness.c" <<'EOF'
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
void t_isort8_run(int64_t *p, int64_t n, int64_t depth, int has_pred, int64_t pred, int64_t seed);
void t_isort4_run(int32_t *p, int64_t n, int64_t depth, int has_pred, int64_t pred, int64_t seed);
static int c8(const void *a, const void *b) { int64_t x = *(const int64_t *)a, y = *(const int64_t *)b; return (x > y) - (x < y); }
static int c4(const void *a, const void *b) { int32_t x = *(const int32_t *)a, y = *(const int32_t *)b; return (x > y) - (x < y); }
int main(void) {
  uint64_t x = 0x9E3779B97F4A7C15ull;
  int cases = 0;
  for (int shape = 0; shape < 6; shape++)
    for (int64_t n = 2; n <= 40000; n = n < 40 ? n + 1 : n * 3 + 7)
      for (int forced = 0; forced < 2; forced++) {
        int64_t *a = malloc((size_t)n * 8), *b = malloc((size_t)n * 8);
        int32_t *c = malloc((size_t)n * 4), *d = malloc((size_t)n * 4);
        for (int64_t i = 0; i < n; i++) {
          x = x * 6364136223846793005ull + 1442695040888963407ull;
          int64_t v = shape == 0 ? ((i & 7) == 0 ? (int64_t)x : (int64_t)(x >> 50) - 4096)
                    : shape == 1 ? i : shape == 2 ? n - i : shape == 3 ? 7
                    : shape == 4 ? (i < n / 2 ? i : n - i) : i % 17;
          a[i] = b[i] = v;
          c[i] = d[i] = (int32_t)v;
        }
        int64_t depth = 0;
        for (int64_t k = n; k > 1 && !forced; k >>= 1) depth += 2;
        t_isort8_run(a, n, depth, 0, 0, n);
        t_isort4_run(c, n, depth, 0, 0, n);
        qsort(b, (size_t)n, 8, c8);
        qsort(d, (size_t)n, 4, c4);
        if (memcmp(a, b, (size_t)n * 8) || memcmp(c, d, (size_t)n * 4)) {
          fprintf(stderr, "FAIL: sort shape=%d n=%lld forced_heap=%d\n", shape, (long long)n, forced);
          return 1;
        }
        cases += 2;
        free(a); free(b); free(c); free(d);
      }
  printf("sort harness: %d cases == qsort\n", cases);
  return 0;
}
EOF
"$CC_BIN" -O1 "$TMP_DIR/sort_harness.c" "$TMP_DIR/sort_probe.s" "${PION_RT_LIB:-$ROOT_DIR/out/libpionrt.a}" -lm -lpthread -o "$TMP_DIR/sort_harness"
"$TMP_DIR/sort_harness"
echo "8. Integer Array.sort (Int/Int64 x 6 shapes, Native + Wasm32, == qsort incl. forced heapsort) -> OK"

echo "PASS: p85_compact_4b_arr"
