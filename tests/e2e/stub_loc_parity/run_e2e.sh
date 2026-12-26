#!/bin/sh
# A `.pionstub` marks (`/*@loc*/`) the nodes whose source position
# non-`--profile` code generation can write (`panic` / `abort` / `debug_assert`,
# and the `#verify` checks of `/ % << >>` except width-independent safe integer
# literals `1 <= d < 128` for `/ %` and `0 <= d < 8` for `<< >>`, also in
# default-argument and `#json(default = ...)` expressions), so importers
# compiled against it write the positions their sources give, and an edit that
# moves no marked node keeps their keys:
#   (a) parity: a cold build (importers read their upstreams' in-memory
#       sources), then for each package alone its codegen artifacts dropped and
#       rebuilt with every other package a HIT (importers read the stubs): the
#       same key, the same SSA, every `.o` object (including chunked `.objs`)
#       byte-equal, and the same executable (macOS: compared without the code
#       signature, which `nativebin` HITs re-sign);
#       covers both sibling layout (including monomorphized cross-package
#       default argument `app -> mid::mid_dflt[Tok] -> base::take`) and nested
#       layout (`app/vendor/base`).
#       A synthesized position-free panic in an upstream instance (a block
#       keeping a `Strong`) is not an unmarked stub node;
#   (b) every position the program reports is the source position: a default
#       argument's `debug_assert` (direct and via `mid::mid_dflt[Tok]`), a
#       `#json(default = panic(..))`, a `#verify` compound `/=` split over
#       lines, a piped `panic`, a `panic` in an interpolation;
#   (c) line moves: a comment above a reported position -> MISS and the new line;
#       inside the `/=` node (between its start and the operator) -> MISS;
#       above a safe `#verify` `/ 2` and `<< 1`, above generic functions that
#       report no position (a `match`, a closure, a `guard`) or below every
#       reported position, or in a non-generic body -> HIT;
#   (d) `--profile` builds see upstream sources: a comment inside `clean` (below
#       every marked node) -> normal build HIT, `--profile` build MISS with the
#       moved `.syms` line updated, and warm `.syms` == cold `.syms`.
# Constructs the stub writer does not yet carry faithfully (or-pattern arms,
# one-element tuples) are left out: they are not positions.
# Runs in the Linux E2E list only (platform-independent front-end behaviour; the
# macOS job is at its time budget); the executable check strips a macOS signature.
# Usage: sh tests/e2e/stub_loc_parity/run_e2e.sh <pionc>
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  *) PIONC="$(CDPATH= cd -- "$(dirname -- "$PIONC")" && pwd)/$(basename -- "$PIONC")" ;;
esac
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
fail() {
  echo "FAIL (stub_loc_parity): $*" >&2
  exit 1
}
IS_MAC=0
case "$(uname -s)" in
  Darwin*) IS_MAC=1 ;;
esac

WS="$TMP_DIR/ws"
mkdir -p "$WS/base/src" "$WS/mid/src" "$WS/app/src"
printf '[workspace]\nmembers = ["base", "mid", "app"]\n' > "$WS/pion.toml"
printf '[package]\nname = "base"\nversion = "0.1.0"\n\n[dependencies]\njson = { std = true }\n' > "$WS/base/pion.toml"
printf '[package]\nname = "mid"\nversion = "0.1.0"\n\n[dependencies]\nbase = { path = "../base" }\n' > "$WS/mid/pion.toml"
printf '[package]\nname = "app"\nversion = "0.1.0"\n\n[dependencies]\nbase = { path = "../base" }\nmid = { path = "../mid" }\njson = { std = true }\n' > "$WS/app/pion.toml"
# `// @<id>` ends the line each case must report.
cat > "$WS/base/src/lib.pion" <<'EOF'
// SLOT_TOP
import "json"
#derive(Json)
pub struct Rec[T] {
  a : Int
  #json(default = panic("jdef-boom")) // @jdef
  b : T
}
// SLOT_DFLT
pub fn take(v : Int, x : Int = {
  debug_assert(v < 0, "dflt-boom") // @dflt
  1
}) -> Int {
  x
}
#verify
pub fn vdiv[T](t : T, d : Int) -> Int {
  let mut n = 47
  n // @cdiv
  // SLOT_IN
  /= d
  n
}
pub fn piped[T](t : T) -> Int {
  "pipe-boom" |> // @pipe
  panic
}
pub fn ipanic[T](t : T, d : Int) -> String {
  "v=\{if d > 0 { panic("ipanic-boom") } else { 1 }}" // @ipanic
}
// SLOT_BELOW
#verify
pub fn vhalf[T](t : T, n : Int) -> Int {
  // SLOT_VSAFE
  (n / 2) + (n << 1)
}
pub fn held[T](t : T) -> Int {
  let v = {
    let s = Strong::new(5)
    s.get()
  }
  v
}
// SLOT_PLAIN_GEN
pub fn clean[T](x : T, n : Int) -> Int {
  // SLOT_PROF_CLEAN
  let f = fn(v : Int) { v * 2 }
  guard n >= 0 else {
    return 0
  }
  match n {
    0 => f(1)
    _ => f(n)
  }
}
pub fn p1(x : Int) -> Int {
  // SLOT_PLAIN
  x + 1
}
pub fn p2(x : Int) -> Int {
  x + 2
}
pub fn p3(x : Int) -> Int {
  x + 3
}
pub fn p4(x : Int) -> Int {
  x + 4
}
EOF
cat > "$WS/mid/src/lib.pion" <<'EOF'
import "base"
pub fn mid_clean[T](x : T) -> Int {
  base::clean(x, 3) + base::p1(1)
}
pub fn mid_dflt[T](x : T, v : Int) -> Int {
  let _ = x
  base::take(v)
}
pub fn m1(x : Int) -> Int {
  x * 2
}
pub fn m2(x : Int) -> Int {
  x * 3
}
pub fn m3(x : Int) -> Int {
  x * 4
}
pub fn m4(x : Int) -> Int {
  x * 5
}
EOF
cat > "$WS/app/src/main.pion" <<'EOF'
import "base"
import "mid"
import "json"
pub struct Tok {
  v : Int
}
#verify
fn run_cdiv(d : Int) -> Int {
  base::vdiv(3, d)
}
#verify
fn run_vhalf(n : Int) -> Int {
  base::vhalf(4, n)
}
pub fn main(world : World) -> Int {
  let args = args_get(world)
  let a = if args.length() > 1 { args[1] } else { "" }
  if a == "jdef" {
    let r : Result[base::Rec[Int], json::DecodeError] = base::Rec::from_json_str("{\"a\": 1}")
    match r {
      Ok(v) => io_println(world, v.a.to_string())
      Err(_) => io_println(world, "err")
    }
  } else if a == "ipanic" {
    io_println(world, base::ipanic(Tok::{ v: 1 }, 1))
  } else if a == "dflt" {
    io_println(world, base::take(3).to_string())
  } else if a == "mdflt" {
    io_println(world, mid::mid_dflt(Tok::{ v: 1 }, 3).to_string())
  } else if a == "cdiv" {
    io_println(world, run_cdiv(0).to_string())
  } else if a == "pipe" {
    io_println(world, base::piped(Tok::{ v: 2 }).to_string())
  } else {
    let s = mid::mid_clean(Tok::{ v: 1 }) + mid::mid_dflt(Tok::{ v: 1 }, -1) + base::clean(Tok::{ v: 2 }, 0) + base::held(Tok::{ v: 3 })
    io_println(world, (s + base::take(-1) + run_cdiv(7) + run_vhalf(10) + mid::m1(2)).to_string())
  }
  0
}
EOF

CASES="jdef dflt mdflt cdiv pipe ipanic"
CAS="$TMP_DIR/cas"
build_dir() { # <app_dir> <cas> <out> [flags...]: prints the trace
  # Every output is named `app` (in its own directory): ld64 derives LC_UUID and
  # the ad-hoc signature identifier from the output name.
  ad="$1"; c="$2"; o="$3"; shift 3
  mkdir -p "$(dirname -- "$o")"
  PION_KEEP_NATIVE_SSA=1 PION_CAS_TRACE=1 PION_CACHE_DIR="$c" "$PIONC" build "$@" "$ad" -o "$o" 2>&1 >/dev/null
}
build() { # <cas> <out> [flags...]: prints the trace
  c="$1"; o="$2"; shift 2
  build_dir "$WS/app" "$c" "$o" "$@"
}
state_of() { # <trace> <pkg>
  printf '%s\n' "$1" | sed -n "s/^\[cas\] pkg=$2 \([A-Z]*\) .*/\1/p" | head -n 1
}
key_of() { # <trace> <pkg>
  printf '%s\n' "$1" | sed -n "s/^\[cas\] pkg=$2 [A-Z]* key=\(p\{0,1\}[0-9a-f]*\).*/\1/p" | head -n 1
}
run_case() { # <bin> <case>: the reported `<file>:<line>` (empty when none)
  set +e
  ro="$("$1" "$2" 2>&1)"
  set -e
  printf '%s\n' "$ro" | sed -n -E 's/.*(panic|failed) at ([^ ]*):[^:]*$/\2/p; s/.*(panic|failed) at ([^ :]*:[0-9]*):.*/\2/p' | head -n 1
}
want_of_file() { # <base_lib_path> <case>: `base/src/lib.pion:<line of its marker>`
  m="$2"
  [ "$m" = "mdflt" ] && m="dflt"
  echo "base/src/lib.pion:$(grep -n "// @$m\$" "$1" | head -n 1 | cut -d: -f1)"
}
same_bin() { # <a> <b>: byte-equal executables; on macOS compared after stripping the code signature (a `nativebin` HIT re-signs)
  if [ "$IS_MAC" = 1 ]; then
    cp "$1" "$TMP_DIR/sb_a"; cp "$2" "$TMP_DIR/sb_b"
    codesign --remove-signature "$TMP_DIR/sb_a" 2>/dev/null || true
    codesign --remove-signature "$TMP_DIR/sb_b" 2>/dev/null || true
    cmp -s "$TMP_DIR/sb_a" "$TMP_DIR/sb_b"
  else
    cmp -s "$1" "$2"
  fi
}
save_pkg_objs() { # <cas> <key_prefix> <dst_dir>
  rm -rf "$3"
  mkdir -p "$3"
  objs_manifest="$(ls "$1/obj/$2"*.objs 2>/dev/null | head -n 1 || true)"
  if [ -n "$objs_manifest" ] && [ -f "$objs_manifest" ]; then
    cp "$objs_manifest" "$3/$(basename -- "$objs_manifest")"
    n_chunks=0
    for ck in $(tail -n +2 "$objs_manifest" | cut -f1); do
      [ -f "$1/obj/$ck.o" ] || fail "missing chunk object $1/obj/$ck.o"
      cp "$1/obj/$ck.o" "$3/$ck.o"
      n_chunks=$((n_chunks + 1))
    done
    [ "$n_chunks" -gt 0 ] || fail "empty chunk manifest $objs_manifest"
  else
    n_objs=0
    for objf in "$1/obj/$2"*.o; do
      [ -f "$objf" ] || continue
      cp "$objf" "$3/$(basename -- "$objf")"
      n_objs=$((n_objs + 1))
    done
    [ "$n_objs" -gt 0 ] || fail "missing object $1/obj/$2*.o"
  fi
}
cmp_pkg_objs() { # <cas> <key> <cold_dir> <label>
  cur_dir="$TMP_DIR/cmp_objs_cur"
  save_pkg_objs "$1" "$2" "$cur_dir"
  cold_list="$(cd "$3" && ls -1 | LC_ALL=C sort)"
  cur_list="$(cd "$cur_dir" && ls -1 | LC_ALL=C sort)"
  [ "$cold_list" = "$cur_list" ] || fail "$4: object file set differs (cold='$cold_list', warm='$cur_list')"
  for f in $cold_list; do
    cmp -s "$3/$f" "$cur_dir/$f" || fail "$4: object $f differs from cold build"
  done
}
check_positions_file() { # <label> <bin> <base_lib_path>
  for c in $CASES; do
    got="$(run_case "$2" "$c")"
    want="$(want_of_file "$3" "$c")"
    [ "$got" = "$want" ] || fail "$1: case $c reports '$got', want '$want'"
  done
}
check_positions() { # <label> <bin>
  check_positions_file "$1" "$2" "$WS/base/src/lib.pion"
}

# (a) parity (sibling layout, including monomorphized cross-pkg default arg mid::mid_dflt -> base::take)
tr0="$(build "$CAS" "$TMP_DIR/o0/app")" || fail "build failed: $tr0"
[ "$(state_of "$tr0" app)" = MISS ] || fail "(a) cold build must MISS: $tr0"
mkdir -p "$TMP_DIR/cold"
for p in base mid app; do
  k="$(key_of "$tr0" "$p")"
  [ -n "$k" ] || fail "(a) no key for $p: $tr0"
  cp "$CAS/ssa/$k"*.ssa "$TMP_DIR/cold/$p.ssa" || fail "(a) no kept SSA for $p"
  save_pkg_objs "$CAS" "$k" "$TMP_DIR/cold/objs_$p"
done
check_positions "(b) cold" "$TMP_DIR/o0/app"
# `base::held` keeps a `Strong` in a block: its instance in `app` lowers that
# block with a synthesized `panic("unreachable")` (no source span), which must
# not be taken for an unmarked stub node.
grep -q 'unreachable' "$TMP_DIR/cold/app.ssa" || fail "(a) app's SSA lacks the synthesized unreachable branch of base::held"
for p in base mid app; do
  k="$(key_of "$tr0" "$p")"
  rm -f "$CAS/obj/$k"* "$CAS/ssa/$k"*
  rm -rf "$CAS/bin"
  tr="$(build "$CAS" "$TMP_DIR/o_$p/app")" || fail "build failed: $tr"
  [ "$(state_of "$tr" "$p")" = MISS ] || fail "(a) $p must MISS after dropping its artifacts: $tr"
  [ "$(key_of "$tr" "$p")" = "$k" ] || fail "(a) $p key changed on warm rebuild"
  for q in base mid app; do
    [ "$q" = "$p" ] || [ "$(state_of "$tr" "$q")" = HIT ] || fail "(a) $q must HIT while $p rebuilds: $tr"
  done
  cmp -s "$(ls "$CAS/ssa/$k"*.ssa | head -n 1)" "$TMP_DIR/cold/$p.ssa" || fail "(a) $p: SSA compiled against stub HITs differs from the cold one"
  cmp_pkg_objs "$CAS" "$k" "$TMP_DIR/cold/objs_$p" "(a) $p"
  same_bin "$TMP_DIR/o_$p/app" "$TMP_DIR/o0/app" || fail "(a) $p: executable differs from the cold one"
  check_positions "(a) warm $p" "$TMP_DIR/o_$p/app"
done
echo "(a) sibling layout per-package rebuild with upstream HITs == cold build (SSA, all .o, executable): OK"
echo "(b) direct & mono default-arg debug_assert / #json default / #verify /= / pipe / interpolation panic report source positions: OK"

# (a2) nested dependency layout: `base` nested under `app/vendor/base`
WSN="$TMP_DIR/ws_nested"
CASN="$TMP_DIR/cas_nested"
mkdir -p "$WSN/app/vendor/base/src" "$WSN/mid/src" "$WSN/app/src"
printf '[workspace]\nmembers = ["app/vendor/base", "mid", "app"]\n' > "$WSN/pion.toml"
cp "$WS/base/pion.toml" "$WSN/app/vendor/base/pion.toml"
printf '[package]\nname = "mid"\nversion = "0.1.0"\n\n[dependencies]\nbase = { path = "../app/vendor/base" }\n' > "$WSN/mid/pion.toml"
printf '[package]\nname = "app"\nversion = "0.1.0"\n\n[dependencies]\nbase = { path = "vendor/base" }\nmid = { path = "../mid" }\njson = { std = true }\n' > "$WSN/app/pion.toml"
cp "$WS/base/src/lib.pion" "$WSN/app/vendor/base/src/lib.pion"
cp "$WS/mid/src/lib.pion" "$WSN/mid/src/lib.pion"
cp "$WS/app/src/main.pion" "$WSN/app/src/main.pion"
trn0="$(build_dir "$WSN/app" "$CASN" "$TMP_DIR/on0/app")" || fail "(a2) nested cold build failed: $trn0"
[ "$(state_of "$trn0" app)" = MISS ] || fail "(a2) nested cold build must MISS: $trn0"
mkdir -p "$TMP_DIR/cold_n"
for p in base mid app; do
  kn="$(key_of "$trn0" "$p")"
  [ -n "$kn" ] || fail "(a2) no key for $p: $trn0"
  cp "$CASN/ssa/$kn"*.ssa "$TMP_DIR/cold_n/$p.ssa" || fail "(a2) no kept SSA for $p"
  save_pkg_objs "$CASN" "$kn" "$TMP_DIR/cold_n/objs_$p"
done
check_positions_file "(a2) nested cold" "$TMP_DIR/on0/app" "$WSN/app/vendor/base/src/lib.pion"
kn_app="$(key_of "$trn0" app)"
rm -f "$CASN/obj/$kn_app"* "$CASN/ssa/$kn_app"*
rm -rf "$CASN/bin"
trn1="$(build_dir "$WSN/app" "$CASN" "$TMP_DIR/on1/app")" || fail "(a2) nested warm build failed: $trn1"
[ "$(state_of "$trn1" base)" = HIT ] || fail "(a2) nested warm base must HIT: $trn1"
[ "$(state_of "$trn1" mid)" = HIT ] || fail "(a2) nested warm mid must HIT: $trn1"
[ "$(state_of "$trn1" app)" = MISS ] || fail "(a2) nested warm app must MISS: $trn1"
[ "$(key_of "$trn1" app)" = "$kn_app" ] || fail "(a2) nested warm app key changed"
cmp -s "$(ls "$CASN/ssa/$kn_app"*.ssa | head -n 1)" "$TMP_DIR/cold_n/app.ssa" || fail "(a2) nested app: SSA differs between cold and warm"
cmp_pkg_objs "$CASN" "$kn_app" "$TMP_DIR/cold_n/objs_app" "(a2) nested app"
same_bin "$TMP_DIR/on1/app" "$TMP_DIR/on0/app" || fail "(a2) nested app: executable differs between cold and warm"
check_positions_file "(a2) nested warm" "$TMP_DIR/on1/app" "$WSN/app/vendor/base/src/lib.pion"
echo "(a2) nested app/vendor/base cold == warm parity (key, positions, SSA, all .o, executable): OK"

# (c) line moves
insert_after() { # <marker>
  awk -v m="$1" '{ print } $0 == m { print "// inserted line" }' "$WS/base/src/lib.pion" > "$WS/base/src/lib.pion.new"
  mv "$WS/base/src/lib.pion.new" "$WS/base/src/lib.pion"
}
move_case() { # <label> <marker> <app HIT|MISS>
  insert_after "$2"
  tr="$(build "$CAS" "$TMP_DIR/o_m/app")" || fail "build failed: $tr"
  [ "$(state_of "$tr" base)" = MISS ] || fail "(c) $1: base must MISS: $tr"
  [ "$(state_of "$tr" app)" = "$3" ] || fail "(c) $1: app must $3: $tr"
  check_positions "(c) $1" "$TMP_DIR/o_m/app"
  echo "(c) $1: base MISS, app $3, positions follow: OK"
}
move_case "comment above every position" "// SLOT_TOP" MISS
move_case "comment above the default argument" "// SLOT_DFLT" MISS
move_case "comment inside the /= node (start and operator apart)" "  // SLOT_IN" MISS
move_case "comment above safe #verify / 2 and << 1" "  // SLOT_VSAFE" HIT
move_case "comment above a generic body that reports no position (closure, guard, match)" "// SLOT_PLAIN_GEN" HIT
move_case "comment below every position" "// SLOT_BELOW" HIT
move_case "comment in a non-generic body" "  // SLOT_PLAIN" HIT
rm -rf "$TMP_DIR/cold_c"
tc="$(build "$TMP_DIR/cold_c" "$TMP_DIR/o_c/app")" || fail "build failed: $tc"
[ "$(key_of "$tc" app)" = "$(key_of "$tr" app)" ] || fail "(c) cold CAS derived another app key"
save_pkg_objs "$CAS" "$(key_of "$tr" app)" "$TMP_DIR/warm_c_objs"
cmp_pkg_objs "$TMP_DIR/cold_c" "$(key_of "$tc" app)" "$TMP_DIR/warm_c_objs" "(c) post-move app"
same_bin "$TMP_DIR/o_c/app" "$TMP_DIR/o_m/app" || fail "(c) warm and cold executables differ after the moves"

# (d) --profile: importers see sources
PROF_RT="${PION_RT_PROF_LIB:-}"
if [ -z "$PROF_RT" ]; then
  for cand in "$(dirname -- "$PIONC")/libpionrt_prof.a" "$(dirname -- "$PIONC")/../lib/libpionrt_prof.a"; do
    if [ -s "$cand" ]; then
      PROF_RT="$cand"
      break
    fi
  done
fi
set +e
prof0_out="$(PION_CACHE_DIR="$CAS" "$PIONC" build --profile=alloc "$WS/app" -o "$TMP_DIR/prof0" 2>&1)"
prof0_rc=$?
set -e
if [ "$prof0_rc" -ne 0 ]; then
  if [ -z "$PROF_RT" ] && printf '%s\n' "$prof0_out" | grep -q 'E_PROFILE_RT_MISSING'; then
    echo "(d) --profile: SKIP (no profiling runtime)"
  else
    fail "(d) --profile initial build failed (rc=$prof0_rc): $prof0_out"
  fi
else
  [ -f "$TMP_DIR/prof0.syms" ] || fail "(d) prof0.syms missing"
  old_clean_line="$(grep -n '^pub fn clean\[T\]' "$WS/base/src/lib.pion" | head -n 1 | cut -d: -f1)"
  grep -q "	clean	mono	.*	base/src/lib.pion	$old_clean_line\$" "$TMP_DIR/prof0.syms" || fail "(d) prof0.syms missing clean mono at base/src/lib.pion:$old_clean_line: $(grep 'base/src/lib.pion' "$TMP_DIR/prof0.syms" || true)"
  # Insert a comment right above `clean`, after every `/*@loc*/`-marked node in `base/src/lib.pion`.
  insert_after "// SLOT_PLAIN_GEN"
  # Normal build must HIT `app` (proving no `/*@loc*/`-marked node moved).
  tn="$(build "$CAS" "$TMP_DIR/o_prof_norm/app")" || fail "(d) normal build failed: $tn"
  [ "$(state_of "$tn" base)" = MISS ] || fail "(d) normal build base must MISS: $tn"
  [ "$(state_of "$tn" app)" = HIT ] || fail "(d) normal build app must HIT after edit above clean: $tn"
  # Profile build must MISS `app` and update `clean`'s mono symbol line in `.syms`.
  tp="$(build "$CAS" "$TMP_DIR/prof1" --profile=alloc)" || fail "(d) --profile rebuild failed: $tp"
  [ "$(state_of "$tp" app)" = MISS ] || fail "(d) --profile app must MISS after a line move above clean: $tp"
  new_clean_line=$((old_clean_line + 1))
  grep -q "	clean	mono	.*	base/src/lib.pion	$new_clean_line\$" "$TMP_DIR/prof1.syms" || fail "(d) prof1.syms did not move clean mono base/src/lib.pion line $old_clean_line -> $new_clean_line: $(grep 'base/src/lib.pion' "$TMP_DIR/prof1.syms" || true)"
  rm -rf "$TMP_DIR/cold_p"
  build "$TMP_DIR/cold_p" "$TMP_DIR/prof2" --profile=alloc >/dev/null || fail "(d) --profile cold build failed"
  cmp -s "$TMP_DIR/prof1.syms" "$TMP_DIR/prof2.syms" || fail "(d) warm and cold --profile .syms differ"
  echo "(d) --profile: edit above clean -> normal HIT, profile MISS, .syms clean mono line $old_clean_line->$new_clean_line, warm == cold: OK"
fi
