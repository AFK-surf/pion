#!/bin/sh
# P125: native String slice spans, scalar Map entries, managed String file reads
# and Channel[String].send without a duplicate deep freeze
# (compiler/src/core/qbe.pion `qbe_emit_span_concat` / `qbe_try_span_bindings` /
# `qbe_entry_plan` / `qbe_try_slice_entry`; runtime `pion_str_slice_data`,
# `pion_str_concat_spans`, `pion_strbuf_push_slice`, `pion_map_scalar_entry`,
# `pion_read_file_obj`; Lean: tests/lean/proofs/QbeStringSpanMapEntry.lean).
# Verifies, in both --release and dev builds:
#   1. semantics / fallback / scanner / owners exit 0 with exactly "ok\n":
#      slice bounds side-effect order, early return inside a bound, chained
#      slices, Map[String, Int64] entry hit / miss / rehash, fresh-key identity,
#      a call that mutates the map (ordinary lookup kept), StringBuilder spans,
#      contains / set pairs, owners replaced inside a bound, 13-part chains.
#   2. order traps at the original slice site after the same side effects
#      (stderr "1 2 3 2" resp. "1 7", then the slice panic, SIGABRT, no stdout).
#   3. fileread: empty, multi-line, binary / UTF-8 / NUL and 300,000-byte files read
#      as String equal fs_read_bytes byte-for-byte; a missing file is Err for
#      both; file text feeds slice spans and scalar map entries.
#   4. SSA: pion_str_concat_spans / pion_str_slice_data / pion_map_scalar_entry /
#      pion_strbuf_push_slice calls are present, fallback keeps pion_map_set.
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"
mkdir -p "$PION_CACHE_DIR" "$TMP_DIR/files" "$TMP_DIR/legacy/release" "$TMP_DIR/legacy/dev" "$TMP_DIR/default/release" "$TMP_DIR/default/dev"

python3 -SE - "$TMP_DIR/files" <<'PY'
import sys
from pathlib import Path
d = Path(sys.argv[1])
(d / 'empty.txt').write_bytes(b'')
(d / 'lines.txt').write_bytes(b'abcdef\nxy\nabc\n\nabcz\nxy')
(d / 'binary.bin').write_bytes(bytes(range(256)) + '日本語'.encode() + b'\x00tail\x00')
(d / 'big.txt').write_bytes(b''.join(b'line %06d %s\n' % (i, b'x' * (i % 23)) for i in range(16000))[:300000])
PY

for MODE in release dev; do
  FLAG=""
  [ "$MODE" = "release" ] && FLAG="--release"
  # Verify execution / trap-order / fileread / SSA parity on default PIR.
  for NAME in semantics order fallback owners scanner fileread; do
    "$PIONC" build $FLAG --emit-ssa "$TMP_DIR/default/$MODE/$NAME.ssa" -o "$TMP_DIR/default/$MODE/$NAME" "$DIR/$NAME.pion"
  done
  python3 -SE "$DIR/check.py" "$TMP_DIR" "$MODE" "$TMP_DIR/default/$MODE"
done

# Zero-leak + scalar Map value types + Array.push move early-return/break regression gate
cat > "$TMP_DIR/adv_zero_leak.pion" <<'PION_EOF'
fn check(ok : Bool, msg : String) -> Unit { if !ok { panic(msg) } }
fn mk(s : String) -> String { s + "#" }
fn call_with(f : (Int) -> Int, x : Int) -> Int { f(x) }

fn nonlast(line : String, n : Int) -> Int {
  let k = line.slice(0, 3)
  let f = fn(x : Int) -> Int { k.length() + x }
  call_with(f, n)
}

fn last_if(line : String, n : Int) -> Int {
  let k = line.slice(0, 3)
  let r = if n > 0 {
    let f = fn(x : Int) -> Int { k.length() + x }
    call_with(f, n)
  } else { 0 }
  r
}

fn ret_if(line : String, n : Int) -> Int {
  let k = line.slice(0, 3)
  if n > 0 {
    let f = fn(x : Int) -> Int { k.length() + x }
    call_with(f, n)
  } else { 0 }
}

struct Pair { a : String; b : String }

fn push_early_ret(s : String, stop : Int) -> Int {
  let out : Array[Pair] = []
  let mut i = 0
  while i < 5 {
    let x = s + i.to_string()
    let y = s + (i + 10).to_string()
    out.push(Pair::{ a: x, b: y })
    if i == stop {
      return out.length()
    }
    i = i + 1
  }
  out.length()
}

fn test_scalar_maps() -> Int {
  let md : Map[String, Double] = Map([])
  let mb : Map[String, Bool] = Map([])
  let mu : Map[String, UInt] = Map([])
  let mc : Map[String, Char] = Map([])
  let src = "alpha,beta"
  let k = src.slice(0, 5)
  let mut i = 0
  while i < 3 {
    match md.get(k) {
      Some(v) => md.set(k, v + 1.5)
      None => md.set(k, 0.5)
    }
    match mb.get(k) {
      Some(v) => mb.set(k, !v)
      None => mb.set(k, true)
    }
    match mu.get(k) {
      Some(v) => mu.set(k, v + 10U)
      None => mu.set(k, 5U)
    }
    match mc.get(k) {
      Some(_) => mc.set(k, 'z')
      None => mc.set(k, 'a')
    }
    i = i + 1
  }
  let ok_d = md.get("alpha").unwrap_or(0.0) == 3.5
  let ok_b = mb.get("alpha").unwrap_or(false)
  let ok_u = mu.get("alpha").unwrap_or(0U) == 25U
  let ok_c = mc.get("alpha").unwrap_or('x') == 'z'
  if ok_d && ok_b && ok_u && ok_c { 1 } else { 0 }
}

pub fn main(w : World) -> Int {
  let mut acc = 0
  let mut i = 0
  while i < 200 {
    acc = acc + nonlast(mk("hello"), i) + last_if(mk("hello"), i + 1) + ret_if(mk("hello"), i + 1)
    i = i + 1
  }
  let p1 = push_early_ret("tag_", 2)
  let p2 = push_early_ret("tag_", 9)
  let sm = test_scalar_maps()
  check(p1 == 3 && p2 == 5 && sm == 1, "adv check failed")
  io_println(w, acc.to_string() + " " + p1.to_string() + " " + p2.to_string() + " " + sm.to_string())
  0
}
PION_EOF
(
  unset PION_RT_LIB PION_RT_CLI_PROF_LIB 2>/dev/null || true
  env -u PION_RT_LIB "$PIONC" run --profile=alloc,rc --retained --sample-rate 1 --json \
    --profile-out "$TMP_DIR/adv_prof.json" "$TMP_DIR/adv_zero_leak.pion" >/dev/null
)
python3 -S - "$TMP_DIR/adv_prof.json" <<'PY_EOF'
import json, sys
d = json.load(open(sys.argv[1]))
m = d["managed"]
assert m["inuse_count"] == 0 and m["inuse_bytes"] == 0, f"p125 closure/push-move leak: {m}"
print(f"p125 [zero-leak]: alloc_count={m['alloc_count']} inuse_count=0 inuse_bytes=0 OK")
PY_EOF

echo "PASS: p125_string_span_map_entry"
