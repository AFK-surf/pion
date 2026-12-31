#!/bin/sh
# E2E: wide sret. `Result[(A, B[, C]), E]` / null-niche `Option[(A, B[, C])]` of non-RC words
# return through a `(1 + n)`-word `%__sret` buffer (`+0` tag, `Ok` / `Some` elements at
# `+8 + 8 * i`, the `Err` payload at `+8`): sret callees box no tuple, non-escaping call sites
# match the buffer in place (`?`, `let (a, b) = f()?`, `Ok((a, b))`, `is Some((x, y))`), a
# `let mut pick : Option[(Int64, Int)]` rebound in a loop allocates nothing, escaping values
# keep their boxes, and every mode prints the same output with 0 leaks: Native dev/release,
# ASan/LSan dev/release, Wasm32 dev/release, plus a guard page under a boxed `Err`.
#
# Usage: sh tests/e2e/sret_wide_scalar_tuple/run_e2e.sh <pionc>
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  *) PIONC="$(CDPATH= cd -- "$(dirname -- "$PIONC")" && pwd)/$(basename -- "$PIONC")" ;;
esac
HERE="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT_DIR="$(CDPATH= cd -- "$HERE/../../.." && pwd)"
SRC="$HERE/twide.pion"
REPRO="$HERE/repro.pion"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"
mkdir -p "$PION_CACHE_DIR"
CC_BIN="${CC:-cc}"

echo "=== E2E: sret_wide_scalar_tuple ==="
fn_body() {
  awk -v f="\$pion_fn_$1(" 'index($0, "function ") && index($0, f) { on = 1 } on { print } on && $0 == "}" { exit }' "$2"
}
"$PIONC" build --emit-ssa "$TMP_DIR/dev.ssa" -o "$TMP_DIR/dev" "$SRC"
# Wide callees write the tag and the elements into `%__sret` and box no tuple.
for f in read_varint decode_varint pick_min deep sum_varints two; do
  BODY="$(fn_body "$f" "$TMP_DIR/dev.ssa")"
  [ -n "$BODY" ] || { echo "FAIL: missing $f in dev SSA" >&2; exit 1; }
  printf '%s\n' "$BODY" | head -1 | grep -q '%__sret' || { echo "FAIL: $f must return through %__sret" >&2; exit 1; }
  if printf '%s\n' "$BODY" | grep -Eq 'pion_alloc|pion_box'; then
    echo "FAIL: $f must not allocate (wide sret)" >&2
    exit 1
  fi
done
# `Ok((value, offset + width))` stores its two elements at `+8` / `+16`.
fn_body read_varint "$TMP_DIR/dev.ssa" | grep -q 'add %__sret, 16' || { echo "FAIL: read_varint must store its second element at %__sret + 16" >&2; exit 1; }
# Escaping call sites box the tuple only on the `Ok` path, reading `+8` alone for `Err`.
fn_body main "$TMP_DIR/dev.ssa" | grep -q '@sret_wel' || { echo "FAIL: main must box escaping wide results by tag" >&2; exit 1; }
"$PIONC" build --release -o "$TMP_DIR/rel" "$SRC"
OUT="$("$TMP_DIR/dev")"
[ "$OUT" = "$("$TMP_DIR/rel")" ] || { echo "FAIL: dev/release outputs differ" >&2; exit 1; }
[ "$OUT" = "$(cat "$HERE/expected.txt")" ] || { echo "FAIL: output differs from expected.txt:" >&2; printf '%s\n' "$OUT" >&2; exit 1; }
echo "sret_wide_scalar_tuple dev/release: OK"

# `read_varint` through `?` and a `probe_alarm` loop: `wide` and `flat` agree, `wide` allocates
# nothing per iteration.
"$PIONC" build --release -o "$TMP_DIR/repro" "$REPRO"
for n in 0 1 1000 4097; do
  A="$("$TMP_DIR/repro" wide "$n")"
  B="$("$TMP_DIR/repro" flat "$n")"
  [ "$A" = "$B" ] || { echo "FAIL: repro n=$n wide ($A) != flat ($B)" >&2; exit 1; }
done
if [ -n "${PION_RT_PROF_LIB:-}" ] && [ -f "${PION_RT_PROF_LIB:-}" ]; then
  for n in 1000 3000; do
    env -u PION_RT_LIB "$PIONC" run --profile=alloc,rc --sample-rate 1 --profile-out "$TMP_DIR/p$n.json" "$REPRO" wide "$n" > /dev/null
  done
  python3 -S - "$TMP_DIR/p1000.json" "$TMP_DIR/p3000.json" <<'PY'
import json, sys
a, b = (json.load(open(p))["managed"] for p in sys.argv[1:3])
if a["alloc_count"] != b["alloc_count"] or a["inuse_count"] != 0 or b["inuse_count"] != 0:
    sys.exit("FAIL: repro wide allocates per iteration or leaks: %r vs %r" % (a, b))
print("repro wide profile=alloc: OK (%d allocations for 1000 and 3000 iterations)" % a["alloc_count"])
PY
else
  echo "repro wide profile=alloc: SKIP (no libpionrt_prof.a)"
fi

UNAME_S="$(uname -s 2>/dev/null || echo unknown)"
if [ "$UNAME_S" = "Darwin" ]; then
  ASAN_OPTS="detect_leaks=0:halt_on_error=1"
else
  ASAN_OPTS="detect_leaks=1:halt_on_error=1:${PION_ASAN_FAST_OPTS:-detect_stack_use_after_return=0:fast_unwind_on_malloc=0}"
fi
ASAN_RT="${PION_RT_ASAN_LIB:-${PION_ASAN_RT_LIB:-}}"
if [ -n "$ASAN_RT" ] && [ -f "$ASAN_RT" ]; then
  for m in "" --release; do
    "$PIONC" build $m --emit-obj "$TMP_DIR/t.o" "$SRC"
    "$CC_BIN" -fsanitize=address "$TMP_DIR/t.o" "$ASAN_RT" -lm -lpthread -o "$TMP_DIR/t_asan"
    [ "$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/t_asan")" = "$OUT" ] || { echo "FAIL: asan ${m:-dev} output" >&2; exit 1; }
    "$PIONC" build $m --emit-obj "$TMP_DIR/r.o" "$REPRO"
    "$CC_BIN" -fsanitize=address "$TMP_DIR/r.o" "$ASAN_RT" -lm -lpthread -o "$TMP_DIR/r_asan"
    [ "$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/r_asan" wide 300)" = "$("$TMP_DIR/repro" flat 300)" ] || { echo "FAIL: asan ${m:-dev} repro" >&2; exit 1; }
  done
  echo "sret_wide_scalar_tuple ASan/LSan dev/release: OK"
elif [ "${PION_REQUIRE_SANITIZERS:-0}" = "1" ]; then
  echo "FAIL: PION_REQUIRE_SANITIZERS=1 but ASan runtime archive is missing" >&2
  exit 1
fi

# Guard page: a boxed `Err` ending a page before a `PROT_NONE` page, copied into a wide
# `%__sret` (`Err` reads `+8` only) and matched.
"$CC_BIN" -std=c11 -O2 -Wall -Wextra -Werror -c "$HERE/guard_helper.c" -o "$TMP_DIR/guard_helper.o"
cat > "$TMP_DIR/cc-guard" <<WRAP
#!/bin/sh
for arg in "\$@"; do
  case "\$arg" in
    -c|-S|-E) exec "$CC_BIN" "\$@" ;;
  esac
done
exec "$CC_BIN" "\$@" "$TMP_DIR/guard_helper.o"
WRAP
chmod +x "$TMP_DIR/cc-guard"
for m in "" --release; do
  CC="$TMP_DIR/cc-guard" PION_CACHE_DIR="$TMP_DIR/cas_guard" "$PIONC" build $m -o "$TMP_DIR/guard" "$HERE/guard.pion"
  G="$("$TMP_DIR/guard")"
  [ "$G" = "wide guard ok a=77 b=1200" ] || { echo "FAIL: guard page ${m:-dev}: '$G'" >&2; exit 1; }
done
echo "sret_wide_scalar_tuple guard page dev/release: OK"

if command -v node >/dev/null 2>&1; then
  for m in "" --release; do
    "$PIONC" build $m --target wasm32 -o "$TMP_DIR/t.wasm" "$SRC"
    [ "$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/t.wasm")" = "$OUT" ] || { echo "FAIL: wasm32 ${m:-dev} output" >&2; exit 1; }
    "$PIONC" build $m --target wasm32 -o "$TMP_DIR/r.wasm" "$REPRO"
    [ "$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/r.wasm" wide 777)" = "$("$TMP_DIR/repro" flat 777)" ] || { echo "FAIL: wasm32 ${m:-dev} repro" >&2; exit 1; }
  done
  echo "sret_wide_scalar_tuple Wasm32 dev/release: OK"
else
  echo "sret_wide_scalar_tuple Wasm32: SKIP (no node)"
fi

# Result[Option[non-RC scalar], E] 3-word wide sret (including ASan free-fill + leak check and Wasm32).
ORES="$HERE/opt_in_res.pion"
for m in "" --release; do
  "$PIONC" build $m -o "$TMP_DIR/ores" "$ORES"
  [ "$("$TMP_DIR/ores")" = "opt_in_res ok" ] || { echo "FAIL: opt_in_res ${m:-dev}" >&2; exit 1; }
done
if [ -n "$ASAN_RT" ] && [ -f "$ASAN_RT" ]; then
  if [ "$UNAME_S" = "Darwin" ]; then
    ORES_ASAN_OPTS="detect_leaks=0:halt_on_error=1:max_free_fill_size=65536:free_fill_byte=221"
  else
    ORES_ASAN_OPTS="detect_leaks=1:halt_on_error=1:max_free_fill_size=65536:free_fill_byte=221:${PION_ASAN_FAST_OPTS:-detect_stack_use_after_return=0:fast_unwind_on_malloc=0}"
  fi
  for m in "" --release; do
    "$PIONC" build $m --emit-obj "$TMP_DIR/ores.o" "$ORES"
    "$CC_BIN" -fsanitize=address "$TMP_DIR/ores.o" "$ASAN_RT" -lm -lpthread -o "$TMP_DIR/ores_asan"
    [ "$(ASAN_OPTIONS="$ORES_ASAN_OPTS" "$TMP_DIR/ores_asan")" = "opt_in_res ok" ] || { echo "FAIL: opt_in_res asan ${m:-dev}" >&2; exit 1; }
  done
  echo "sret_wide_scalar_tuple opt_in_res ASan/LSan dev/release: OK"
fi
if command -v node >/dev/null 2>&1; then
  for m in "" --release; do
    "$PIONC" build $m --target wasm32 -o "$TMP_DIR/ores.wasm" "$ORES"
    [ "$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/ores.wasm")" = "opt_in_res ok" ] || { echo "FAIL: opt_in_res wasm32 ${m:-dev}" >&2; exit 1; }
  done
  WPROF_OUT="$("$PIONC" run --target wasm32 --profile=alloc,rc --profile-out "$TMP_DIR/ores_wprof.json" "$ORES" | head -n 1)"
  [ "$WPROF_OUT" = "opt_in_res ok" ] || { echo "FAIL: opt_in_res wasm32 --profile: '$WPROF_OUT'" >&2; exit 1; }
  python3 -S - "$TMP_DIR/ores_wprof.json" <<'PY'
import json, sys
m = json.load(open(sys.argv[1]))["managed"]
if m["inuse_count"] != 0:
    sys.exit("FAIL: opt_in_res wasm32 --profile leaked: %r" % (m,))
PY
  echo "sret_wide_scalar_tuple opt_in_res Wasm32 dev/release/--profile: OK"
fi

# P0 double-free/UAF regressions across unannotated closures, tuples, for-loop vars,
# Option[Result[Int, Int]], Option[Option[Int]], and preexisting Option[(Int, Result[Int, Int])].
P0SRC="$HERE/p0_all_forms.pion"
for m in "" --release; do
  "$PIONC" build $m -o "$TMP_DIR/p0" "$P0SRC"
  [ "$("$TMP_DIR/p0")" = "p0_all_forms ok" ] || { echo "FAIL: p0_all_forms ${m:-dev}" >&2; exit 1; }
done
if [ -n "$ASAN_RT" ] && [ -f "$ASAN_RT" ]; then
  for m in "" --release; do
    "$PIONC" build $m --emit-obj "$TMP_DIR/p0.o" "$P0SRC"
    "$CC_BIN" -fsanitize=address "$TMP_DIR/p0.o" "$ASAN_RT" -lm -lpthread -o "$TMP_DIR/p0_asan"
    [ "$(ASAN_OPTIONS="$ORES_ASAN_OPTS" "$TMP_DIR/p0_asan")" = "p0_all_forms ok" ] || { echo "FAIL: p0_all_forms asan ${m:-dev}" >&2; exit 1; }
  done
  echo "sret_wide_scalar_tuple p0_all_forms ASan/LSan dev/release: OK"
fi
if command -v node >/dev/null 2>&1; then
  for m in "" --release; do
    "$PIONC" build $m --target wasm32 -o "$TMP_DIR/p0.wasm" "$P0SRC"
    [ "$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/p0.wasm")" = "p0_all_forms ok" ] || { echo "FAIL: p0_all_forms wasm32 ${m:-dev}" >&2; exit 1; }
  done
  echo "sret_wide_scalar_tuple p0_all_forms Wasm32 dev/release: OK"
fi

# Cross-package call returning Result[Option[UInt64], IoError]
XPKG="$TMP_DIR/xpkg_wro"
mkdir -p "$XPKG/lib" "$XPKG/app"
cat > "$XPKG/lib/pion.toml" <<'EOF'
[package]
name = "wrolib"
version = "0.1.0"
EOF
cat > "$XPKG/lib/lib.pion" <<'EOF'
pub enum IoError { Closed; Busy }
pub fn xtake(x : UInt64, mode : Int) -> Result[Option[UInt64], IoError] {
  if mode == 2 { Err(IoError::Closed) }
  else if mode == 1 { Ok(None) }
  else { Ok(Some(x)) }
}
EOF
cat > "$XPKG/app/pion.toml" <<'EOF'
[package]
name = "wroapp"
version = "0.1.0"
[dependencies]
wrolib = { path = "../lib" }
EOF
cat > "$XPKG/app/main.pion" <<'EOF'
import "wrolib"
pub fn main(world : World) -> Int {
  let a = match wrolib::xtake(42UL, 0) { Ok(Some(v)) => v; _ => 0UL }
  let b = match wrolib::xtake(42UL, 1) { Ok(None) => 1; _ => 0 }
  let c = match wrolib::xtake(42UL, 2) { Err(wrolib::IoError::Closed) => 1; _ => 0 }
  let d = match wrolib::xtake(77UL, 0) { Ok(opt) => opt.unwrap_or(0UL); Err(_) => 0UL }
  if a != 42UL || b != 1 || c != 1 || d != 77UL {
    io_println(world, "FAIL xpkg")
    return 1
  }
  io_println(world, "xpkg opt_in_res ok")
  0
}
EOF
"$PIONC" build --release -o "$TMP_DIR/xpkg_app" "$XPKG/app"
[ "$("$TMP_DIR/xpkg_app")" = "xpkg opt_in_res ok" ] || { echo "FAIL: xpkg opt_in_res" >&2; exit 1; }
echo "sret_wide_scalar_tuple xpkg opt_in_res: OK"

# Cross-package wide sret for 9..=16 field POD val structs (Result[Pod9, IoErr], Option[Pod14], Result[Pod16, IoErr]).
XV16="$TMP_DIR/xpkg_val16"
mkdir -p "$XV16/lib" "$XV16/app"
cat > "$XV16/lib/pion.toml" <<'EOF'
[package]
name = "wvslib"
version = "0.1.0"
EOF
cat > "$XV16/lib/lib.pion" <<'EOF'
pub enum IoErr {
  Closed
  BadCode(Int)
}
pub enum TcpState {
  Listen
  SynSent
  Established
  TimeWait
}
pub val struct Pod9 {
  a0 : Int; a1 : Int; a2 : Bool; a3 : Int; a4 : Int; a5 : Bool; a6 : Int; a7 : Int; a8 : Int
}
pub val struct Pod14 {
  state : TcpState; ca_ok : Bool; retrans : Int; rtt : Int64; rttvar : Int64
  cwnd : Int; ssthresh : Int; rcv_mss : Int; snd_mss : Int; lost : Int
  bytes_acked : Int64; bytes_received : Int64; notsent : Int; pacing : Int64
}
pub val struct Pod16 {
  f0 : Int; f1 : Int64; f2 : Bool; f3 : TcpState; f4 : Int; f5 : Int64; f6 : Bool; f7 : Int
  f8 : Int; f9 : Int64; f10 : Bool; f11 : TcpState; f12 : Int; f13 : Int64; f14 : Bool; f15 : Int
}
pub fn make_pod9(n : Int) -> Result[Pod9, IoErr] {
  if n < 0 { return Err(IoErr::BadCode(-n)) }
  if n == 99999 { return Err(IoErr::Closed) }
  Ok(Pod9::{
    a0: n + 1, a1: n + 2, a2: (n & 1) == 0,
    a3: n + 3, a4: n + 4, a5: (n & 2) != 0,
    a6: n + 5, a7: n + 6, a8: n + 7,
  })
}
pub fn make_pod14(n : Int) -> Option[Pod14] {
  if n < 0 { return None }
  let st = match n & 3 {
    0 => TcpState::Listen
    1 => TcpState::SynSent
    2 => TcpState::Established
    _ => TcpState::TimeWait
  }
  Some(Pod14::{
    state: st, ca_ok: (n & 1) == 0, retrans: n + 1, rtt: n.to_int64() * 10L,
    rttvar: n.to_int64() * 3L, cwnd: n + 10, ssthresh: n + 20, rcv_mss: 1460,
    snd_mss: 1448, lost: n & 7, bytes_acked: n.to_int64() * 100L,
    bytes_received: n.to_int64() * 200L, notsent: n + 5, pacing: n.to_int64() * 1000L,
  })
}
pub fn make_pod16(n : Int) -> Result[Pod16, IoErr] {
  if n < 0 { return Err(IoErr::Closed) }
  let st0 = if (n & 1) == 0 { TcpState::Established } else { TcpState::Listen }
  let st1 = if (n & 2) == 0 { TcpState::SynSent } else { TcpState::TimeWait }
  Ok(Pod16::{
    f0: n + 1, f1: n.to_int64() + 10L, f2: (n & 1) == 0, f3: st0,
    f4: n + 2, f5: n.to_int64() + 20L, f6: (n & 2) != 0, f7: n + 3,
    f8: n + 4, f9: n.to_int64() + 30L, f10: (n & 4) == 0, f11: st1,
    f12: n + 5, f13: n.to_int64() + 40L, f14: (n & 8) != 0, f15: n + 6,
  })
}
EOF
cat > "$XV16/app/pion.toml" <<'EOF'
[package]
name = "wvsapp"
version = "0.1.0"
[dependencies]
wvslib = { path = "../lib" }
EOF
cat > "$XV16/app/main.pion" <<'EOF'
import "wvslib"
fn state_ord(s : wvslib::TcpState) -> Int {
  match s {
    wvslib::TcpState::Listen => 0
    wvslib::TcpState::SynSent => 1
    wvslib::TcpState::Established => 2
    wvslib::TcpState::TimeWait => 3
  }
}
fn hot_pod9(iters : Int) -> Int64 {
  let mut acc = 0L; let mut i = 0
  while i < iters {
    match wvslib::make_pod9(i) {
      Ok(p) => {
        acc = acc + p.a0.to_int64() + p.a1.to_int64() + (if p.a2 { 1L } else { 0L }) +
          p.a3.to_int64() + p.a4.to_int64() + (if p.a5 { 2L } else { 0L }) +
          p.a6.to_int64() + p.a7.to_int64() + p.a8.to_int64()
      }
      Err(_) => acc = acc - 1L
    }
    i = i + 1
  }
  acc
}
fn hot_pod14(iters : Int) -> Int64 {
  let mut acc = 0L; let mut i = 0
  while i < iters {
    if wvslib::make_pod14(i) is Some(info) {
      acc = acc + state_ord(info.state).to_int64() + (if info.ca_ok { 1L } else { 0L }) +
        info.retrans.to_int64() + info.rtt + info.rttvar + info.cwnd.to_int64() +
        info.ssthresh.to_int64() + info.rcv_mss.to_int64() + info.snd_mss.to_int64() +
        info.lost.to_int64() + info.bytes_acked + info.bytes_received +
        info.notsent.to_int64() + info.pacing
    }
    i = i + 1
  }
  acc
}
fn hot_pod16(iters : Int) -> Int64 {
  let mut acc = 0L; let mut i = 0
  while i < iters {
    match wvslib::make_pod16(i) {
      Ok(p) => {
        acc = acc + p.f0.to_int64() + p.f1 + (if p.f2 { 1L } else { 0L }) + state_ord(p.f3).to_int64() +
          p.f4.to_int64() + p.f5 + (if p.f6 { 2L } else { 0L }) + p.f7.to_int64() +
          p.f8.to_int64() + p.f9 + (if p.f10 { 4L } else { 0L }) + state_ord(p.f11).to_int64() +
          p.f12.to_int64() + p.f13 + (if p.f14 { 8L } else { 0L }) + p.f15.to_int64()
      }
      Err(_) => acc = acc - 1L
    }
    i = i + 1
  }
  acc
}
pub fn main(world : World) -> Int {
  let s9 = hot_pod9(200)
  let s14 = hot_pod14(200)
  let s16 = hot_pod16(200)
  let e9a = match wvslib::make_pod9(-7) { Err(wvslib::IoErr::BadCode(c)) => c; _ => -1 }
  let e9b = match wvslib::make_pod9(99999) { Err(wvslib::IoErr::Closed) => 1; _ => 0 }
  let n14 = match wvslib::make_pod14(-1) { None => 1; _ => 0 }
  let e16 = match wvslib::make_pod16(-1) { Err(wvslib::IoErr::Closed) => 1; _ => 0 }
  if e9a != 7 || e9b != 1 || n14 != 1 || e16 != 1 { io_println(world, "FAIL err/none"); return 1 }
  let arr9 : Array[Result[wvslib::Pod9, wvslib::IoErr]] = []
  arr9.push(wvslib::make_pod9(10)); arr9.push(wvslib::make_pod9(-3))
  let arr14 : Array[Option[wvslib::Pod14]] = []
  arr14.push(wvslib::make_pod14(11)); arr14.push(wvslib::make_pod14(-1))
  let clo9 = fn(x : Int) -> Result[wvslib::Pod9, wvslib::IoErr] { wvslib::make_pod9(x) }
  let clo14 = fn(x : Int) -> Option[wvslib::Pod14] { wvslib::make_pod14(x) }
  let br9 = if true { wvslib::make_pod9(20) } else { wvslib::make_pod9(-5) }
  let br14 = if false { wvslib::make_pod14(-1) } else { wvslib::make_pod14(21) }
  let ok9 = (match arr9[0] { Ok(p) => p.a0 == 11 && p.a1 == 12 && p.a2 && p.a3 == 13 && p.a4 == 14 && p.a5 && p.a6 == 15 && p.a7 == 16 && p.a8 == 17; _ => false }) &&
    (match arr9[1] { Err(wvslib::IoErr::BadCode(3)) => true; _ => false }) &&
    (match clo9(30) { Ok(p) => p.a0 == 31 && p.a2 && p.a5 && p.a8 == 37; _ => false }) &&
    (match br9 { Ok(p) => p.a0 == 21 && p.a2 && !p.a5 && p.a8 == 27; _ => false })
  let ok14 = (match arr14[0] {
      Some(info) => state_ord(info.state) == 3 && !info.ca_ok && info.retrans == 12 && info.rtt == 110L &&
        info.rttvar == 33L && info.cwnd == 21 && info.ssthresh == 31 && info.rcv_mss == 1460 &&
        info.snd_mss == 1448 && info.lost == 3 && info.bytes_acked == 1100L && info.bytes_received == 2200L &&
        info.notsent == 16 && info.pacing == 11000L
      None => false
    }) && (match arr14[1] { None => true; _ => false }) &&
    (match clo14(30) { Some(info) => state_ord(info.state) == 2 && info.pacing == 30000L && info.notsent == 35; _ => false }) &&
    (match br14 { Some(info) => state_ord(info.state) == 1 && info.bytes_received == 4200L && info.cwnd == 31; _ => false })
  if !ok9 || !ok14 || s9 != 145200L || s14 != 26798200L || s16 != 225268L {
    io_println(world, "FAIL xpkg_val16")
    return 1
  }
  io_println(world, "xpkg val16 ok")
  0
}
EOF
for m in "" --release; do
  "$PIONC" build $m -o "$TMP_DIR/xpkg_v16" "$XV16/app"
  [ "$("$TMP_DIR/xpkg_v16")" = "xpkg val16 ok" ] || { echo "FAIL: xpkg_val16 ${m:-dev}" >&2; exit 1; }
done
if [ -n "${PION_RT_PROF_LIB:-}" ] && [ -f "${PION_RT_PROF_LIB:-}" ]; then
  env -u PION_RT_LIB "$PIONC" build --release --profile=alloc,rc -o "$TMP_DIR/xpkg_v16_prof" "$XV16/app"
  PION_PROF_MODES=7 PION_PROF_SAMPLE_RATE=1 PION_PROF_OUT="$TMP_DIR/xpkg_v16.raw" "$TMP_DIR/xpkg_v16_prof" > /dev/null
  "$PIONC" profile summary --json --sort alloc_bytes --top 30 "$TMP_DIR/xpkg_v16.raw" > "$TMP_DIR/xpkg_v16.json"
  python3 -S - "$TMP_DIR/xpkg_v16.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
if d["managed"]["inuse_count"] != 0:
    sys.exit("FAIL: xpkg_val16 leaked: %r" % (d["managed"],))
for fn in d.get("top_functions", []):
    nm = fn.get("name", "")
    if nm in ("hot_pod9", "hot_pod14", "hot_pod16"):
        if fn.get("self_alloc_bytes", 0) != 0 or fn.get("cum_alloc_bytes", 0) != 0 or fn.get("alloc_count", 0) != 0:
            sys.exit("FAIL: xpkg_val16 hot loop allocated: %r" % (fn,))
print("sret_wide_scalar_tuple xpkg val16 profile: OK (0 B in hot_pod9/hot_pod14/hot_pod16)")
PY
fi
if [ -n "$ASAN_RT" ] && [ -f "$ASAN_RT" ]; then
  cat > "$TMP_DIR/cc-asan" <<WRAP
#!/bin/sh
for arg in "\$@"; do
  case "\$arg" in
    -c|-S|-E) exec "$CC_BIN" "\$@" ;;
  esac
done
exec "$CC_BIN" -fsanitize=address "\$@"
WRAP
  chmod +x "$TMP_DIR/cc-asan"
  for m in "" --release; do
    CC="$TMP_DIR/cc-asan" PION_RT_LIB="$ASAN_RT" PION_CACHE_DIR="$TMP_DIR/cas_xv16_asan" \
      "$PIONC" build $m -o "$TMP_DIR/xv16_asan" "$XV16/app"
    [ "$(ASAN_OPTIONS="$ORES_ASAN_OPTS" "$TMP_DIR/xv16_asan")" = "xpkg val16 ok" ] || { echo "FAIL: xpkg_val16 asan ${m:-dev}" >&2; exit 1; }
  done
  echo "sret_wide_scalar_tuple xpkg val16 ASan/LSan dev/release: OK"
fi
if command -v node >/dev/null 2>&1; then
  for m in "" --release; do
    "$PIONC" build $m --target wasm32 -o "$TMP_DIR/xv16.wasm" "$XV16/app"
    [ "$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/xv16.wasm")" = "xpkg val16 ok" ] || { echo "FAIL: xpkg_val16 wasm32 ${m:-dev}" >&2; exit 1; }
  done
  echo "sret_wide_scalar_tuple xpkg val16 Wasm32 dev/release: OK"
fi
echo "sret_wide_scalar_tuple xpkg val16: OK"
echo "[PASS] sret_wide_scalar_tuple"
