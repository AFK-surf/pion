#!/bin/sh
# E2E: Wasm32 complementary-shift rotate folding (i32/i64 rotl/rotr), signed `sar`
# non-folding safety, side-effect single-eval, and native i32/i64.popcnt lowering.
# Compares Native (dev + --release) vs Wasm32 (dev + --release on Node).
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
WASM_RT="$ROOT_DIR/runtime/pion_wasm_rt.mjs"

if ! command -v node >/dev/null 2>&1; then
  echo "SKIP: wasm_rot_popcnt (node not found)"
  exit 0
fi

TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

cat <<'EOF' > "$TMP_DIR/rot_popcnt.pion"
fn side_bump(cnt : FixedArray[Int], v : UInt) -> UInt {
  cnt[0] = cnt[0] + 1
  v ^ 0xA5A55A5AU
}

fn side_bump_k(cnt : FixedArray[Int], k : Int) -> Int {
  cnt[0] = cnt[0] * 10 + 3
  k
}

fn const_rot_u32(x : UInt) -> UInt64 {
  let mut h : UInt64 = 0UL
  let r0_or = (x << 0U) | (x >> 32U)
  let r0_xr = (x << 0U) ^ (x >> 32U)
  let r0_ad = (x << 0U) + (x >> 32U)
  let r32_or = (x << 32U) | (x >> 0U)
  let r32_xr = (x << 32U) ^ (x >> 0U)
  let r32_ad = (x << 32U) + (x >> 0U)
  let r1 = (x << 1U) | (x >> 31U)
  let r7 = (x >> 7U) ^ (x << 25U)
  let r15 = (x << 15U) + (x >> 17U)
  let r16 = (x >> 16U) | (x << 16U)
  let r31 = (x >> 31U) + (x << 1U)
  let mut y = x
  let sig1 = ((y >> 6U) | (y << 26U)) ^ ((y >> 11U) | (y << 21U)) ^ ((y >> 25U) | (y << 7U))
  y = sig1 + 0x9E3779B9U
  let b3 = ((y ^ x) >> 16U) | ((y ^ x) << 16U)
  let vals : FixedArray[UInt] = [r0_or, r0_xr, r0_ad, r32_or, r32_xr, r32_ad, r1, r7, r15, r16, r31, sig1, b3]
  let mut i = 0
  while i < vals.length() {
    h = (h * 131UL) ^ vals[i].to_uint64()
    i = i + 1
  }
  h
}

fn const_rot_u64(x : UInt64) -> UInt64 {
  let mut h : UInt64 = 0UL
  let r0_or = (x << 0) | (x >> 64)
  let r0_xr = (x << 0) ^ (x >> 64)
  let r0_ad = (x << 0) + (x >> 64)
  let r64_or = (x << 64) | (x >> 0)
  let r1 = (x << 1) | (x >> 63)
  let r7 = (x >> 7) ^ (x << 57)
  let r15 = (x << 15) + (x >> 49)
  let r16 = (x >> 16) | (x << 48)
  let r31 = (x << 31) ^ (x >> 33)
  let r32 = (x >> 32) + (x << 32)
  let r63 = (x >> 63) | (x << 1)
  let bad32 = (x << 7) | (x >> 25)
  let vals : FixedArray[UInt64] = [r0_or, r0_xr, r0_ad, r64_or, r1, r7, r15, r16, r31, r32, r63, bad32]
  let mut i = 0
  while i < vals.length() {
    h = (h * 131UL) ^ vals[i]
    i = i + 1
  }
  h
}

fn signed_sar_cases(x32 : Int, x64 : Int64, k : Int) -> UInt64 {
  let s32_c1 = (x32 >> 1) | (x32 << 31)
  let s32_c7 = (x32 >> 7) ^ (x32 << 25)
  let s32_c16 = (x32 >> 16) + (x32 << 16)
  let s32_d = (x32 >> k) | (x32 << (32 - k))
  let s64_c1 = (x64 >> 1) | (x64 << 63)
  let s64_c7 = (x64 >> 7) ^ (x64 << 57)
  let s64_d = (x64 >> k) | (x64 << (64 - k))
  let mut h : UInt64 = 0UL
  h = (h * 131UL) ^ s32_c1.reinterpret_as_uint().to_uint64()
  h = (h * 131UL) ^ s32_c7.reinterpret_as_uint().to_uint64()
  h = (h * 131UL) ^ s32_c16.reinterpret_as_uint().to_uint64()
  h = (h * 131UL) ^ s32_d.reinterpret_as_uint().to_uint64()
  h = (h * 131UL) ^ s64_c1.reinterpret_as_uint64()
  h = (h * 131UL) ^ s64_c7.reinterpret_as_uint64()
  h = (h * 131UL) ^ s64_d.reinterpret_as_uint64()
  h
}

fn dyn_rot_u32(x : UInt, k : Int) -> UInt64 {
  let a = (x << k) | (x >> (32 - k))
  let b = (x >> k) | (x << (32 - k))
  let c = (x << (k & 31)) | (x >> ((0 - k) & 31))
  let d = (x << k) ^ (x >> (32 - k))
  let e = (x << k) + (x >> (32 - k))
  let f = (x << (k & 15)) | (x >> ((32 - k) & 31))
  let mut h : UInt64 = 0UL
  h = (h * 131UL) ^ a.to_uint64()
  h = (h * 131UL) ^ b.to_uint64()
  h = (h * 131UL) ^ c.to_uint64()
  h = (h * 131UL) ^ d.to_uint64()
  h = (h * 131UL) ^ e.to_uint64()
  h = (h * 131UL) ^ f.to_uint64()
  h
}

fn dyn_rot_u64(x : UInt64, k : Int) -> UInt64 {
  let a = (x << k) | (x >> (64 - k))
  let b = (x >> k) | (x << (64 - k))
  let c = (x << (k & 63)) | (x >> ((0 - k) & 63))
  let d = (x << k) ^ (x >> (64 - k))
  let e = (x << k) + (x >> (64 - k))
  let f = (x << k) | (x >> (32 - k))
  let mut h : UInt64 = 0UL
  h = (h * 131UL) ^ a
  h = (h * 131UL) ^ b
  h = (h * 131UL) ^ c
  h = (h * 131UL) ^ d
  h = (h * 131UL) ^ e
  h = (h * 131UL) ^ f
  h
}

fn popcnt_cases() -> Int {
  let s32 : FixedArray[Int] = [0, 1, -1, -2147483648, 2147483647, 0x55555555, 0x12345678]
  let u32 : FixedArray[UInt] = [0U, 1U, 0xFFFFFFFFU, 0x80000000U, 0xAAAAAAAAU, 0xF0F00F0FU]
  let s64 : FixedArray[Int64] = [0L, 1L, -1L, -9223372036854775808L, 9223372036854775807L, 0x5555555555555555L]
  let u64 : FixedArray[UInt64] = [0UL, 1UL, 0xFFFFFFFFFFFFFFFFUL, 0x8000000000000000UL, 0x0123456789ABCDEFUL]
  let mut acc = 0
  let mut i = 0
  while i < s32.length() {
    acc = acc * 37 + s32[i].count_ones()
    i = i + 1
  }
  i = 0
  while i < u32.length() {
    acc = acc * 37 + u32[i].count_ones()
    i = i + 1
  }
  i = 0
  while i < s64.length() {
    acc = acc * 37 + s64[i].count_ones()
    i = i + 1
  }
  i = 0
  while i < u64.length() {
    acc = acc * 37 + u64[i].count_ones()
    i = i + 1
  }
  acc
}

pub fn main(world : World) -> Int {
  let xs32 : FixedArray[UInt] = [0U, 1U, 0x80000000U, 0xFFFFFFFFU, 0x12345678U, 0xDEADBEEFU]
  let xs64 : FixedArray[UInt64] = [0UL, 1UL, 0x8000000000000000UL, 0xFFFFFFFFFFFFFFFFUL, 0x0123456789ABCDEFUL]
  let is32 : FixedArray[Int] = [0, 1, -1, -2147483648, 2147483647, -123456789]
  let is64 : FixedArray[Int64] = [0L, 1L, -1L, -9223372036854775808L, 9223372036854775807L, -9876543210123L]
  let ks : FixedArray[Int] = [-1, 0, 1, 7, 15, 16, 31, 32, 33, 63, 64, 65]
  let mut h : UInt64 = 0UL
  let mut i = 0
  while i < xs32.length() {
    h = (h * 1099511628211UL) ^ const_rot_u32(xs32[i])
    let mut ki = 0
    while ki < ks.length() {
      h = (h * 1099511628211UL) ^ dyn_rot_u32(xs32[i], ks[ki])
      ki = ki + 1
    }
    i = i + 1
  }
  i = 0
  while i < xs64.length() {
    h = (h * 1099511628211UL) ^ const_rot_u64(xs64[i])
    let mut ki = 0
    while ki < ks.length() {
      h = (h * 1099511628211UL) ^ dyn_rot_u64(xs64[i], ks[ki])
      ki = ki + 1
    }
    i = i + 1
  }
  i = 0
  while i < is32.length() {
    let mut ki = 0
    while ki < ks.length() {
      h = (h * 1099511628211UL) ^ signed_sar_cases(is32[i], is64[i], ks[ki])
      ki = ki + 1
    }
    i = i + 1
  }
  let cnt : FixedArray[Int] = [0]
  let sv = side_bump(cnt, 0x13579BDFU)
  let sk = side_bump_k(cnt, 7)
  let sr = (sv << sk) | (sv >> (32 - sk))
  let pc = popcnt_cases()
  io_println(world, h.to_string() + ":" + sr.to_string() + ":" + cnt[0].to_string() + ":" + pc.to_string())
  0
}
EOF

"$PIONC" build -o "$TMP_DIR/nat_dev" "$TMP_DIR/rot_popcnt.pion"
"$PIONC" build --release -o "$TMP_DIR/nat_rel" "$TMP_DIR/rot_popcnt.pion"
"$PIONC" build --target wasm32 -o "$TMP_DIR/wasm_dev.wasm" "$TMP_DIR/rot_popcnt.pion"
"$PIONC" build --release --target wasm32 -o "$TMP_DIR/wasm_rel.wasm" "$TMP_DIR/rot_popcnt.pion"

NAT_DEV=$("$TMP_DIR/nat_dev")
NAT_REL=$("$TMP_DIR/nat_rel")
WASM_DEV=$(node "$WASM_RT" "$TMP_DIR/wasm_dev.wasm")
WASM_REL=$(node "$WASM_RT" "$TMP_DIR/wasm_rel.wasm")

echo "wasm_rot_popcnt: nat_dev=$NAT_DEV nat_rel=$NAT_REL wasm_dev=$WASM_DEV wasm_rel=$WASM_REL"
[ "$NAT_DEV" = "$NAT_REL" ] || { echo "FAIL: native dev/rel mismatch" >&2; exit 1; }
[ "$NAT_REL" = "$WASM_DEV" ] || { echo "FAIL: native/wasm dev mismatch" >&2; exit 1; }
[ "$NAT_REL" = "$WASM_REL" ] || { echo "FAIL: native/wasm rel mismatch" >&2; exit 1; }

# Verify side_bump ran once and side_bump_k ran once (0*10+3 -> 1*10+3 = 13).
case "$NAT_REL" in
  *:13:*) ;;
  *) echo "FAIL: side-effect count mismatch in $NAT_REL (expected :13:)" >&2; exit 1 ;;
esac

python3 - "$TMP_DIR/wasm_rel.wasm" <<'PY'
import sys

data = open(sys.argv[1], "rb").read()
def read_u32(b, p, end):
    v = s = 0
    while p < end:
        c = b[p]; p += 1
        v |= (c & 0x7F) << s
        if not (c & 0x80):
            return v, p
        s += 7
    raise ValueError("truncated u32")

def skip_leb(b, p, end):
    while p < end:
        c = b[p]; p += 1
        if not (c & 0x80):
            return p
    return end

counts = {}
pos = 8
while pos < len(data):
    sid = data[pos]; pos += 1
    slen, sstart = read_u32(data, pos, len(data))
    send = sstart + slen
    if sid == 10:
        fcnt, p = read_u32(data, sstart, send)
        for _ in range(fcnt):
            blen, bstart = read_u32(data, p, send)
            bend = bstart + blen
            p = bend
            nvec, q = read_u32(data, bstart, bend)
            for _ in range(nvec):
                _, q = read_u32(data, q, bend)
                q += 1
            while q < bend:
                op = data[q]; q += 1
                counts[op] = counts.get(op, 0) + 1
                if op in (0x02, 0x03, 0x04):
                    if q < bend and 0x40 <= data[q] <= 0x7F:
                        q += 1
                    else:
                        q = skip_leb(data, q, bend)
                elif op in (0x0C, 0x0D, 0x10, 0x20, 0x21, 0x22, 0x23, 0x24, 0x3F, 0x40):
                    q = skip_leb(data, q, bend)
                elif op == 0x0E:
                    tc, q = read_u32(data, q, bend)
                    for _ in range(tc + 1):
                        q = skip_leb(data, q, bend)
                elif op == 0x11:
                    q = skip_leb(data, q, bend)
                    q = skip_leb(data, q, bend)
                elif 0x28 <= op <= 0x3E:
                    q = skip_leb(data, q, bend)
                    q = skip_leb(data, q, bend)
                elif op in (0x41, 0x42):
                    q = skip_leb(data, q, bend)
                elif op == 0x43:
                    q += 4
                elif op == 0x44:
                    q += 8
                elif op == 0xFC:
                    sub, q = read_u32(data, q, bend)
                    if sub == 10:
                        q = skip_leb(data, q, bend)
                        q = skip_leb(data, q, bend)
                    elif sub == 11:
                        q = skip_leb(data, q, bend)
                elif op == 0xFD:
                    sub, q = read_u32(data, q, bend)
                    if sub <= 11 or sub in (92, 93):
                        q = skip_leb(data, q, bend)
                        q = skip_leb(data, q, bend)
                    elif sub in (12, 13):
                        q += 16
                    elif 21 <= sub <= 34:
                        q += 1
                    elif 84 <= sub <= 91:
                        q = skip_leb(data, q, bend)
                        q = skip_leb(data, q, bend)
                        q += 1
    pos = send

i32_rot = counts.get(0x77, 0) + counts.get(0x78, 0)
i64_rot = counts.get(0x89, 0) + counts.get(0x8A, 0)
i32_pop = counts.get(0x69, 0)
i64_pop = counts.get(0x7B, 0)
print(f"wasm_rot_popcnt opcodes: i32.rotl={counts.get(0x77,0)} i32.rotr={counts.get(0x78,0)} i64.rotl={counts.get(0x89,0)} i64.rotr={counts.get(0x8A,0)} i32.popcnt={i32_pop} i64.popcnt={i64_pop} i32.shr_s={counts.get(0x75,0)} i64.shr_s={counts.get(0x87,0)}")
assert i32_rot >= 10, f"expected >=10 i32 rotl/rotr, got {i32_rot}"
assert i64_rot >= 8, f"expected >=8 i64 rotl/rotr, got {i64_rot}"
assert i32_pop >= 2, f"expected >=2 i32.popcnt, got {i32_pop}"
assert i64_pop >= 2, f"expected >=2 i64.popcnt, got {i64_pop}"
assert counts.get(0x75, 0) >= 1 and counts.get(0x87, 0) >= 1, "signed sar must remain shr_s"
PY

echo "wasm_rot_popcnt ok"
