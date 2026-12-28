#!/bin/sh
# Incremental no-op / body-edit caches of the multi-file unit build path:
#   fsum   the package signature summary (`summarize_file_sigs`: sigs_hash,
#          const units, constant-initialization plan, function effects) is a
#          CAS entry `fsum:<key>` (`usig/<key>.fsum`), keyed by the compiler
#          fingerprint, the package name and the sha256 of every unit
#          signature text (the `.sigh` records of `usig/<key>.rec`);
#   hstat  source hashes are reused while a file's stat fingerprint (dev, ino,
#          size, mtime_ns, ctime_ns) is unchanged (`hstat/<paths>.tsv`);
#   osha   a CAS object's sha256 for the link-level early cutoff key is
#          recorded beside it (`obj/<key>.osha`, same fingerprint rule).
#   tcset  a package with a bodied C export, or with both a mutable global
#          and a checked thread boundary, reuses every unit only for
#          an input set recorded as type-checked as a whole (`fsum:` domain,
#          `drv_tcset_key`), else it type-checks the package first.
# Incremental and cold builds must have the same linked image (see lib.sh).
# PION_SIG_VERIFY_DEMAND=1 recomputes the summary on a hit and fails
# on any difference. PION_TEST_STAT_RACY_MS=0 turns the "changed within the
# timestamp granularity" check off so fresh files are cached at once (no sleep).
set -eu
. "$(dirname -- "$0")/../lib.sh"

ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
PIONC="${1:-$ROOT_DIR/out/pionc2}"
case "$PIONC" in
  /*) ;;
  *) PIONC="$PWD/$PIONC" ;;
esac
TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/pion fsum e2e.XXXXXX")
trap 'rm -rf "$TMP_DIR"' EXIT

export PION_QBE="${PION_QBE:-$ROOT_DIR/out/qbe}"
export PION_RT_LIB="${PION_RT_LIB:-$ROOT_DIR/out/libpionrt.a}"
export PION_TEST_STAT_RACY_MS=0
unset PION_SIG_VERIFY_DEMAND PION_CAS_TRACE PION_TRACE_CAS || true

fail() {
  echo "FAIL: fsum_stat_cache $*" >&2
  exit 1
}
sha256_of() {
  if command -v sha256sum > /dev/null 2>&1; then
    sha256sum "$1" | cut -c1-64
  else
    shasum -a 256 "$1" | cut -c1-64
  fi
}

# Read the index once per build. The last row for each key wins.
check_usig_sizes() {
  python3 -S - "$1" "$2" "$3" <<'PY'
from pathlib import Path
import sys

root, mode, label = Path(sys.argv[1]), sys.argv[2], sys.argv[3]
sizes = {}
with (root / "index.tsv").open() as index:
    for line in index:
        key, size, *_ = line.split("\t")
        sizes[key] = size
recs = list((root / "usig").glob("*.rec"))
if not recs:
    raise SystemExit(f"FAIL: {label} no usig/*.rec")
for r in recs:
    key = "usig:" + r.stem
    want = r.stat().st_size
    actual = int(sizes.get(key, -1))
    if actual < want or (mode == "exact" and actual != want):
        raise SystemExit(f"FAIL: {label} index.tsv size for {key} ({actual}), disk ({want})")
PY
}

# Sections 1-11 and 12-14 have separate fixtures. Keep 12 and 13
# together: they share the checked-input and diagnostic helpers.
summary_cases() {
SRC="$TMP_DIR/pkg"
CAS="$TMP_DIR/cas"
mkdir -p "$SRC"
# Constants call local functions, so the summary needs the full planner.
cat > "$SRC/a.pion" <<'PION'
let BASE : Int = seed(3)
let LABEL : String = tag("v") + BASE.to_string()
fn seed(x : Int) -> Int { x * 7 }
fn tag(s : String) -> String { s + "-" }
PION
cat > "$SRC/b.pion" <<'PION'
pub fn scale(xs : Array[Int], k : Int) -> Int {
  let mut i = 0
  let mut acc = 0
  while i < xs.length() {
    xs[i] = xs[i] * k
    acc = acc + xs[i]
    i = i + 1
  }
  acc
}
PION
cat > "$SRC/main.pion" <<'PION'
pub fn main(world : World) -> Unit {
  let xs = [1, 2, 3]
  io_println(world, LABEL + ":" + scale(xs, BASE).to_string())
}
PION

N=0
# build <cas> [env...]: build the package into $TMP_DIR/out<N>/app.bin (one
# file name: Mach-O ad-hoc signatures embed it), keep stderr in $TMP_DIR/err
build() {
  cas="$1"
  shift
  N=$((N + 1))
  mkdir -p "$TMP_DIR/out$N"
  env PION_CACHE_DIR="$cas" PION_CAS_TRACE=1 "$@" "$PIONC" build -o "$TMP_DIR/out$N/app.bin" \
    "$SRC/a.pion" "$SRC/b.pion" "$SRC/main.pion" 2> "$TMP_DIR/err" || { cat "$TMP_DIR/err" >&2; return 1; }
  BIN="$TMP_DIR/out$N/app.bin"
}
expect_fsum() {
  grep -q "^\[cas\] fsum=[^ ]* $1 " "$TMP_DIR/err" || { cat "$TMP_DIR/err" >&2; fail "$2: want fsum $1"; }
}
expect_run() {
  got=$("$BIN") || fail "$2: run failed"
  [ "$got" = "$1" ] || fail "$2: output '$got', want '$1'"
}
# same_as_cold <what>: a cold build of the current sources links the same bytes.
same_as_cold() {
  inc="$BIN"
  build "$TMP_DIR/cold$N" || fail "$1: cold build failed"
  same_linked_image "$inc" "$BIN" || fail "$1: incremental binary differs from a cold build"
}

echo "=== fsum/hstat/osha [1/14]: cold, first incremental (MISS), no-op (HIT) ==="
build "$CAS" || fail "cold build failed"
expect_run "v-21:126" cold
build "$CAS" || fail "first incremental failed"
expect_fsum MISS "first incremental"
ls "$CAS"/usig/*.fsum > /dev/null 2>&1 || fail "no usig/*.fsum recorded"
unit_recs_open "$CAS"
[ "$(ls "$CAS.recs"/*.sigh | wc -l | tr -d ' ')" -eq 3 ] || fail "want one .sigh per unit"
for h in "$CAS.recs"/*.sigh; do
  want=$(sha256_of "${h%.sigh}.sig")
  [ "$(cat "$h")" = "$want" ] || fail "$(basename "$h") is not the sha256 of its .sig"
done
build "$CAS" || fail "no-op failed"
expect_fsum HIT no-op
expect_run "v-21:126" no-op
echo "  cold -> MISS (recorded) -> HIT (OK)"

echo "=== fsum/hstat/osha [2/14]: body edit keeps the summary, signature edit replaces it ==="
sed 's/acc = acc + xs\[i\]/acc = acc + xs[i] + 1/' "$SRC/b.pion" > "$SRC/b.new" && mv "$SRC/b.new" "$SRC/b.pion"
build "$CAS" || fail "body edit failed"
expect_fsum HIT "body edit"
expect_run "v-21:129" "body edit"
same_as_cold "body edit"
build "$CAS" env PION_SIG_VERIFY_DEMAND=1 || fail "verified hit failed"
expect_fsum HIT "verified hit"
printf 'pub fn extra() -> Int { 1 }\n' >> "$SRC/b.pion"
build "$CAS" || fail "signature edit failed"
expect_fsum MISS "signature edit"
expect_run "v-21:129" "signature edit"
same_as_cold "signature edit"
echo "  body edit HIT, verify HIT, new pub fn MISS, binaries == cold (OK)"

echo "=== fsum/hstat/osha [3/14]: damaged and tampered summaries ==="
build "$CAS" || fail "warm-up failed"
expect_fsum HIT warm-up
for f in "$CAS"/usig/*.fsum; do head -c 20 "$f" > "$f.cut" && mv "$f.cut" "$f"; done
build "$CAS" || fail "truncated summary build failed"
expect_fsum MISS "truncated summary"
same_as_cold "truncated summary"
build "$CAS" || fail "re-record failed"
expect_fsum HIT "re-recorded summary"
for f in "$CAS"/usig/*.fsum; do
  sed '/^h /y/0123456789abcdef/123456789abcdef0/' "$f" > "$f.t" && mv "$f.t" "$f"
done
mkdir -p "$TMP_DIR/tamper"
set +e
env PION_CACHE_DIR="$CAS" PION_SIG_VERIFY_DEMAND=1 "$PIONC" build -o "$TMP_DIR/tamper/app.bin" \
  "$SRC/a.pion" "$SRC/b.pion" "$SRC/main.pion" > "$TMP_DIR/tamper.out" 2>&1
rc=$?
set -e
[ "$rc" -ne 0 ] || fail "PION_SIG_VERIFY_DEMAND=1 accepted a tampered summary"
grep -q "PION_SIG_VERIFY_DEMAND mismatch" "$TMP_DIR/tamper.out" || fail "tampered summary: $(cat "$TMP_DIR/tamper.out")"
echo "  truncated -> MISS + re-record, tampered -> verify error (OK)"

echo "=== fsum/hstat/osha [4/14]: stat cache never serves a stale source hash ==="
CAS2="$TMP_DIR/cas2"
build "$CAS2" || fail "hstat cold failed"
build "$CAS2" || fail "hstat warm failed"
ls "$CAS2"/hstat/*.tsv > /dev/null 2>&1 || fail "no hstat/*.tsv recorded"
expect_run "v-21:129" "hstat warm"
# Same size, same mtime: only ctime (and the content) moves.
stamp=$(mktemp "$TMP_DIR/stamp.XXXXXX")
touch -r "$SRC/a.pion" "$stamp"
sed 's/x \* 7/x \* 8/' "$SRC/a.pion" > "$SRC/a.new"
cat "$SRC/a.new" > "$SRC/a.pion"
rm -f "$SRC/a.new"
touch -r "$stamp" "$SRC/a.pion"
build "$CAS2" || fail "same-size same-mtime edit failed"
expect_run "v-24:147" "same-size same-mtime edit"
same_as_cold "same-size same-mtime edit"
# With the default racy window a just-written file is hashed, never recorded.
build "$CAS2" env PION_TEST_STAT_RACY_MS=60000 || fail "racy build failed"
expect_run "v-24:147" "racy window"
echo "  same-size + same-mtime rewrite rebuilt, binaries == cold (OK)"

echo "=== fsum/hstat/osha [5/14]: object hash sidecars & index.tsv size accounting ==="
n_osha=0
for o in "$CAS2"/obj/*.osha; do
  [ -e "$o" ] || continue
  obj="${o%.osha}.o"
  want=$(sha256_of "$obj")
  [ "$(cut -f2 "$o")" = "$want" ] || fail "$(basename "$o") does not hold its object's sha256"
  # Verify index.tsv accounts for both .o and .osha sizes.
  ek=$(basename "$o" .osha)
  idx_sz=$(awk -F '\t' -v k="$ek" '$1 == k { print $2 }' "$CAS2/index.tsv" | tail -n 1)
  obj_sz=$(wc -c < "$obj")
  sidecar_sz=$(wc -c < "$o")
  want_sz=$((obj_sz + sidecar_sz))
  [ -n "$idx_sz" ] && [ "$idx_sz" -ge "$want_sz" ] || fail "index.tsv size for $ek ($idx_sz) < .o+.osha ($want_sz)"
  # A sidecar whose fingerprint no longer matches is ignored.
  printf 'x:1:2:3:4\t%s\n' "$(printf '0%.0s' $(seq 64))" > "$o"
  n_osha=$((n_osha + 1))
done
[ "$n_osha" -gt 0 ] || fail "no obj/*.osha recorded"
check_usig_sizes "$CAS2" minimum "stale osha"
build "$CAS2" || fail "stale osha build failed"
expect_run "v-24:147" "stale osha"
same_as_cold "stale osha"
echo "  $n_osha sidecars hold their object's sha256, index.tsv accounted, stale ignored (OK)"

echo "=== fsum/hstat/osha [6/14]: malformed .fsum & FIFO sidecars degrade cleanly to MISS ==="
# 6a: illegal 4th flag char, old fsum2/fsum3 headers, bad generic units, non-hex sigs_hash, and int32-overflow n_order all MISS & recover.
for f in "$CAS2"/usig/*.fsum; do
  sed 's/^b .*/b 001x/' "$f" > "$f.m" && mv "$f.m" "$f"
done
build "$CAS2" || fail "bad flags fsum build failed"
expect_fsum MISS "bad flags fsum"
for f in "$CAS2"/usig/*.fsum; do
  sed '1s/^fsum4$/fsum2/' "$f" > "$f.m" && mv "$f.m" "$f"
done
build "$CAS2" || fail "old fsum2 header build failed"
expect_fsum MISS "old fsum2 header"
# An fsum3 text (no `g` generic-units line) and a non-ascending `g` line MISS too.
for f in "$CAS2"/usig/*.fsum; do
  sed -e '1s/^fsum4$/fsum3/' -e '/^g /d' "$f" > "$f.m" && mv "$f.m" "$f"
done
build "$CAS2" || fail "old fsum3 build failed"
expect_fsum MISS "old fsum3 without generic units"
for f in "$CAS2"/usig/*.fsum; do
  sed 's/^g .*/g 1,0/' "$f" > "$f.m" && mv "$f.m" "$f"
done
build "$CAS2" || fail "bad generic units fsum build failed"
expect_fsum MISS "non-ascending generic units"
for f in "$CAS2"/usig/*.fsum; do
  sed 's/^h .*/h not_a_valid_64_hex_hash/' "$f" > "$f.m" && mv "$f.m" "$f"
done
build "$CAS2" || fail "bad hash fsum build failed"
expect_fsum MISS "bad hash fsum"
for f in "$CAS2"/usig/*.fsum; do
  sed 's/^o .*/o 2147483647/' "$f" > "$f.m" && mv "$f.m" "$f"
done
build "$CAS2" || fail "overflow n_order fsum build failed"
expect_fsum MISS "overflow n_order fsum"
build "$CAS2" || fail "fsum recovery hit failed"
expect_fsum HIT "fsum recovery hit"
# 6b: FIFO in hstat/ or as the unit records must never block on POSIX.
for tsv in "$CAS2"/hstat/*.tsv; do
  rm -f "$tsv"
  mkfifo "$tsv"
done
for rec in "$CAS2"/usig/*.rec; do
  rm -f "$rec"
  mkfifo "$rec"
done
build "$CAS2" || fail "FIFO sidecar build failed"
expect_run "v-24:147" "FIFO sidecar"
echo "  malformed .fsum -> MISS, FIFO sidecars non-blocking (OK)"

echo "=== fsum/hstat/osha [7/14]: ancestor-directory symlink version switching ==="
CAS3="$TMP_DIR/cas3"
V1="$TMP_DIR/ver1"
V2="$TMP_DIR/ver2"
LINK="$TMP_DIR/cur_pkg"
mkdir -p "$V1" "$V2"
cp "$SRC/a.pion" "$SRC/b.pion" "$SRC/main.pion" "$V1/"
cp "$SRC/a.pion" "$SRC/b.pion" "$SRC/main.pion" "$V2/"
sed 's/x \* 8/x * 9/' "$V2/a.pion" > "$V2/a.new" && mv "$V2/a.new" "$V2/a.pion"
ln -s "$V1" "$LINK"
mkdir -p "$TMP_DIR/sym1" "$TMP_DIR/sym2" "$TMP_DIR/sym3" "$TMP_DIR/sym1c" "$TMP_DIR/sym2c"
env PION_CACHE_DIR="$CAS3" "$PIONC" build -o "$TMP_DIR/sym1/app.bin" "$LINK/a.pion" "$LINK/b.pion" "$LINK/main.pion" || fail "symlink v1 cold failed"
env PION_CACHE_DIR="$CAS3" "$PIONC" build -o "$TMP_DIR/sym1/app.bin" "$LINK/a.pion" "$LINK/b.pion" "$LINK/main.pion" || fail "symlink v1 warm failed"
[ "$("$TMP_DIR/sym1/app.bin")" = "v-24:147" ] || fail "symlink v1 wrong output"
ln -sfn "$V2" "$LINK"
env PION_CACHE_DIR="$CAS3" "$PIONC" build -o "$TMP_DIR/sym2/app.bin" "$LINK/a.pion" "$LINK/b.pion" "$LINK/main.pion" || fail "symlink v2 failed"
[ "$("$TMP_DIR/sym2/app.bin")" = "v-27:165" ] || fail "symlink v2 wrong output"
BIN="$TMP_DIR/sym2/app.bin"
SRC="$V2"
same_as_cold "symlink v2"
ln -sfn "$V1" "$LINK"
env PION_CACHE_DIR="$CAS3" "$PIONC" build -o "$TMP_DIR/sym3/app.bin" "$LINK/a.pion" "$LINK/b.pion" "$LINK/main.pion" || fail "symlink v1 return failed"
[ "$("$TMP_DIR/sym3/app.bin")" = "v-24:147" ] || fail "symlink v1 return wrong output"
BIN="$TMP_DIR/sym3/app.bin"
SRC="$V1"
same_as_cold "symlink v1 return"
echo "  ancestor symlink v1 -> v2 -> v1 matches cold builds (OK)"

echo "=== fsum/hstat/osha [8/14]: CoW fork worker crash recovery (after_sig & before_ack) ==="
F8="$TMP_DIR/fork8_pkg"
mkdir -p "$F8"
for i in 1 2 3 4 5 6 7; do
  printf 'pub fn f%d(x : Int) -> Int { x + %d }\n' "$i" "$i" > "$F8/u$i.pion"
done
cat > "$F8/main.pion" <<'PION'
pub fn main(w : World) -> Unit {
  let s = f1(1) + f2(1) + f3(1) + f4(1) + f5(1) + f6(1) + f7(1)
  io_println(w, "fork8=" + s.to_string())
}
PION
for cmode in before_ack after_sig; do
  FCAS="$TMP_DIR/cas_fork_$cmode"
  FOUT="$TMP_DIR/out_fork_$cmode/app.bin"
  FLOG="$TMP_DIR/fork_$cmode.log"
  mkdir -p "$TMP_DIR/out_fork_$cmode"
  env PION_CACHE_DIR="$FCAS" PION_TRACE_CAS=1 PION_TEST_FORK_USIG_CRASH="$cmode" \
    "$PIONC" build --jobs 8 -o "$FOUT" \
    "$F8/u1.pion" "$F8/u2.pion" "$F8/u3.pion" "$F8/u4.pion" \
    "$F8/u5.pion" "$F8/u6.pion" "$F8/u7.pion" "$F8/main.pion" \
    2>"$FLOG" || { cat "$FLOG" >&2; fail "fork crash $cmode build failed"; }
  case "$(uname -s)" in
    Linux|Darwin)
      grep -q 'emit worker exited with status 72' "$FLOG" \
        || { cat "$FLOG" >&2; fail "fork crash $cmode did not observe worker exit 72"; }
      ;;
  esac
  [ "$("$FOUT")" = "fork8=35" ] || fail "fork crash $cmode wrong output"
  unit_recs_open "$FCAS"
  n_sig=$(ls "$FCAS.recs"/*.sig 2>/dev/null | wc -l | tr -d ' ')
  n_sigh=$(ls "$FCAS.recs"/*.sigh 2>/dev/null | wc -l | tr -d ' ')
  n_stub=$(ls "$FCAS.recs"/*.stub 2>/dev/null | wc -l | tr -d ' ')
  [ "$n_sig" -eq 8 ] && [ "$n_sigh" -eq 8 ] && [ "$n_stub" -eq 8 ] \
    || fail "fork crash $cmode sidecar counts: sig=$n_sig sigh=$n_sigh stub=$n_stub (want 8/8/8)"
  check_usig_sizes "$FCAS" exact "fork crash $cmode"
done
echo "  fork crash before_ack & after_sig: 8/8 sig/sigh/stub & index.tsv exact (OK)"

# The Pass 3 pool hands each worker every task in its `go` file, so the only
# write to a worker's control pipe is `1`: a worker exiting right after its
# first task (before_ack) never turns the build process's next write into
# EPIPE, which once threw away the whole pool (and its exit status) at random.
rep=1
while [ "$rep" -le 10 ]; do
  FCAS="$TMP_DIR/cas_fork_rep$rep"
  FOUT="$TMP_DIR/out_fork_rep$rep/app.bin"
  FLOG="$TMP_DIR/fork_rep$rep.log"
  mkdir -p "$TMP_DIR/out_fork_rep$rep"
  env PION_CACHE_DIR="$FCAS" PION_TRACE_CAS=1 PION_CAS_TRACE=1 PION_TEST_FORK_USIG_CRASH=before_ack \
    "$PIONC" build --jobs 8 -o "$FOUT" \
    "$F8/u1.pion" "$F8/u2.pion" "$F8/u3.pion" "$F8/u4.pion" \
    "$F8/u5.pion" "$F8/u6.pion" "$F8/u7.pion" "$F8/main.pion" \
    2>"$FLOG" || { cat "$FLOG" >&2; fail "fork crash repeat $rep build failed"; }
  case "$(uname -s)" in
    Linux|Darwin)
      grep -q 'par_pass3 emit=workers' "$FLOG" \
        || { cat "$FLOG" >&2; fail "fork crash repeat $rep did not hand emission to the Pass 3 pool"; }
      grep -q 'emit worker exited with status 72' "$FLOG" \
        || { cat "$FLOG" >&2; fail "fork crash repeat $rep did not observe worker exit 72"; }
      ;;
  esac
  [ "$("$FOUT")" = "fork8=35" ] || fail "fork crash repeat $rep wrong output"
  unit_recs_open "$FCAS"
  n_sig=$(ls "$FCAS.recs"/*.sig 2>/dev/null | wc -l | tr -d ' ')
  n_sigh=$(ls "$FCAS.recs"/*.sigh 2>/dev/null | wc -l | tr -d ' ')
  n_stub=$(ls "$FCAS.recs"/*.stub 2>/dev/null | wc -l | tr -d ' ')
  [ "$n_sig" -eq 8 ] && [ "$n_sigh" -eq 8 ] && [ "$n_stub" -eq 8 ] \
    || fail "fork crash repeat $rep sidecar counts: sig=$n_sig sigh=$n_sigh stub=$n_stub (want 8/8/8)"
  left=$(find "$FCAS/ssa_tmp" -mindepth 1 -type d 2>/dev/null | wc -l | tr -d ' ')
  [ "$left" -eq 0 ] || fail "fork crash repeat $rep left $left stage directories"
  rep=$((rep + 1))
done
echo "  Pass 3 pool before_ack x10: exit 72 seen, 8/8 sidecars, no stage left (OK)"

# Also verify narrow `--jobs 4`: >= 16 KiB missed source uses CoW fork workers
# and recovers from worker crash, while tiny < 16 KiB stays in-process (no fork).
F4_TINY="$TMP_DIR/fork_j4_tiny"
mkdir -p "$F4_TINY" "$TMP_DIR/out_fork4_tiny"
printf 'pub fn g1(x : Int) -> Int { x + 1 }\n' > "$F4_TINY/u1.pion"
printf 'pub fn g2(x : Int) -> Int { x + 2 }\n' > "$F4_TINY/u2.pion"
cat > "$F4_TINY/main.pion" <<'PION'
pub fn main(w : World) -> Unit {
  io_println(w, "fork4tiny=" + (g1(10) + g2(20)).to_string())
}
PION
env PION_CACHE_DIR="$TMP_DIR/cas_fork4_tiny" PION_TRACE_CAS=1 PION_TEST_FORK_USIG_CRASH=before_ack \
  "$PIONC" build --jobs 4 -o "$TMP_DIR/out_fork4_tiny/app.bin" \
  "$F4_TINY/u1.pion" "$F4_TINY/u2.pion" "$F4_TINY/main.pion" \
  2>"$TMP_DIR/fork4_tiny.log" || { cat "$TMP_DIR/fork4_tiny.log" >&2; fail "fork4 tiny build failed"; }
[ "$("$TMP_DIR/out_fork4_tiny/app.bin")" = "fork4tiny=33" ] || fail "fork4 tiny wrong output"
if grep -q 'emit worker exited with status 72' "$TMP_DIR/fork4_tiny.log"; then
  cat "$TMP_DIR/fork4_tiny.log" >&2
  fail "tiny < 16 KiB --jobs 4 build unexpectedly forked emit workers"
fi

F4_BIG="$TMP_DIR/fork_j4_big"
mkdir -p "$F4_BIG" "$TMP_DIR/out_fork4_big"
python3 -S - "$F4_BIG" <<'PY'
import os, sys
d = sys.argv[1]
pad = "// " + ("x" * 76) + "\n"
# 4 units totaling > 20 KiB so --jobs 4 triggers CoW fork emission
for i in range(1, 4):
    with open(os.path.join(d, f"u{i}.pion"), "w") as f:
        f.write(pad * 90)
        f.write(f"pub fn h{i}(x : Int) -> Int {{ x + {i} }}\n")
with open(os.path.join(d, "main.pion"), "w") as f:
    f.write("pub fn main(w : World) -> Unit {\n")
    f.write("  let s = h1(1) + h2(1) + h3(1)\n")
    f.write('  io_println(w, "fork4big=" + s.to_string())\n')
    f.write("}\n")
PY
FCAS4="$TMP_DIR/cas_fork4_big"
env PION_CACHE_DIR="$FCAS4" PION_TRACE_CAS=1 PION_TEST_FORK_USIG_CRASH=before_ack \
  "$PIONC" build --jobs 4 -o "$TMP_DIR/out_fork4_big/app.bin" \
  "$F4_BIG/u1.pion" "$F4_BIG/u2.pion" "$F4_BIG/u3.pion" "$F4_BIG/main.pion" \
  2>"$TMP_DIR/fork4_big.log" || { cat "$TMP_DIR/fork4_big.log" >&2; fail "fork4 big crash build failed"; }
case "$(uname -s)" in
  Linux|Darwin)
    grep -q 'emit worker exited with status 72' "$TMP_DIR/fork4_big.log" \
      || { cat "$TMP_DIR/fork4_big.log" >&2; fail "fork4 big crash did not observe worker exit 72"; }
    ;;
esac
[ "$("$TMP_DIR/out_fork4_big/app.bin")" = "fork4big=9" ] || fail "fork4 big wrong output"
unit_recs_open "$FCAS4"
n_sig4=$(ls "$FCAS4.recs"/*.sig 2>/dev/null | wc -l | tr -d ' ')
n_sigh4=$(ls "$FCAS4.recs"/*.sigh 2>/dev/null | wc -l | tr -d ' ')
n_stub4=$(ls "$FCAS4.recs"/*.stub 2>/dev/null | wc -l | tr -d ' ')
[ "$n_sig4" -eq 4 ] && [ "$n_sigh4" -eq 4 ] && [ "$n_stub4" -eq 4 ] \
  || fail "fork4 big sidecar counts: sig=$n_sig4 sigh=$n_sigh4 stub=$n_stub4 (want 4/4/4)"
check_usig_sizes "$FCAS4" exact "fork4 big"
echo "  narrow --jobs 4: <16 KiB stays in-process & >=16 KiB forks + recovers 4/4 sidecars (OK)"

echo "=== fsum/hstat/osha [9/14]: cold build pre-records .fsum for simple/builtin-ctor consts (warm #1 HIT) ==="
F9="$TMP_DIR/cold_fsum_pkg"
CAS9="$TMP_DIR/cas_cold_fsum"
mkdir -p "$F9" "$TMP_DIR/out9a" "$TMP_DIR/out9b"
cat > "$F9/consts.pion" <<'PION'
struct SpanLike { file : String, line : Int }
let K_SPAN : SpanLike = SpanLike::{ file: "", line: 0 }
let K_BASE : Int = 40
let K_CHAIN : Int = K_ALIAS
let K_SUM : Int = K_CHAIN + 2
let K_ATOM : AtomicInt = AtomicInt::new(0)
let K_MU : Mutex[Array[Int]] = Mutex::new([])
PION
cat > "$F9/main.pion" <<'PION'
let K_ALIAS : Int = K_BASE
pub fn main(w : World) -> Unit {
  let _ = K_ATOM.fetch_add(1)
  K_MU.with_lock(fn(_xs : Array[Int]) -> Unit { () })
  io_println(w, "coldfsum=" + (K_SUM + K_SPAN.line).to_string())
}
PION
env PION_CACHE_DIR="$CAS9" PION_CAS_TRACE=1 "$PIONC" build -o "$TMP_DIR/out9a/app.bin" \
  "$F9/consts.pion" "$F9/main.pion" 2>"$TMP_DIR/err9a" || { cat "$TMP_DIR/err9a" >&2; fail "cold fsum cold build failed"; }
[ "$("$TMP_DIR/out9a/app.bin")" = "coldfsum=42" ] || fail "cold fsum wrong output"
n_fsum9=$(ls "$CAS9"/usig/*.fsum 2>/dev/null | wc -l | tr -d ' ')
[ "$n_fsum9" -eq 1 ] || fail "cold build did not pre-record usig/*.fsum (got $n_fsum9)"
fsum9=$(ls "$CAS9"/usig/*.fsum)
fk9="fsum:$(basename "$fsum9" .fsum)"
idx9=$(awk -F '\t' -v k="$fk9" '$1 == k { print $2 }' "$CAS9/index.tsv" | tail -n 1)
want9=$(python3 -S -c 'import os,sys; print(os.path.getsize(sys.argv[1]))' "$fsum9")
[ -n "$idx9" ] && [ "$idx9" -eq "$want9" ] || fail "cold fsum index.tsv size ($idx9) != disk ($want9)"
env PION_CACHE_DIR="$CAS9" PION_CAS_TRACE=1 PION_SIG_VERIFY_DEMAND=1 "$PIONC" build -o "$TMP_DIR/out9b/app.bin" \
  "$F9/consts.pion" "$F9/main.pion" 2>"$TMP_DIR/err9b" || { cat "$TMP_DIR/err9b" >&2; fail "cold fsum warm #1 failed"; }
grep -q '^\[cas\] fsum=[^ ]* HIT ' "$TMP_DIR/err9b" || { cat "$TMP_DIR/err9b" >&2; fail "warm #1 after cold build missed fsum"; }
[ "$("$TMP_DIR/out9b/app.bin")" = "coldfsum=42" ] || fail "cold fsum warm #1 wrong output"
unit_recs_open "$CAS9"
grep -q '^#cfalias K_CHAIN|K_ALIAS$' "$CAS9.recs"/*.sig || fail "missing cross-unit alias"
echo "  cross-unit data alias chain: first warm fsum HIT under demand verification"
# Verify Tier-1 lite usig contract: fn-bearing .sig starts with #sig-lite without fn #fdep,
# and zero .fsig/.fsigh records are materialized on the fast path (even under verify).
grep -q '^#sig-lite$' "$CAS9.recs"/*.sig || fail "fast-path package did not emit #sig-lite .sig"
if grep -q '^#fdep main|' "$CAS9.recs"/*.sig; then
  fail "fast-path package unexpectedly emitted eager fn #fdep in .sig"
fi
n_fsig9=$(ls "$CAS9.recs"/*.fsig "$CAS9.recs"/*.fsigh 2>/dev/null | wc -l | tr -d ' ')
[ "$n_fsig9" -eq 0 ] || fail "fast-path package unexpectedly materialized $n_fsig9 .fsig/.fsigh files"
# Signature edit followed by body edit on a package with a struct-literal const (#cfdef ...|?)
# must stay on Tier-1 (0 .fsig/.fsigh materialized) and pass PION_SIG_VERIFY_DEMAND=1.
mkdir -p "$TMP_DIR/out9c" "$TMP_DIR/out9d"
cat >> "$F9/main.pion" <<'PION'
pub fn extra_sig(x : Int) -> Int { x + 1 }
PION
env PION_CACHE_DIR="$CAS9" PION_CAS_TRACE=1 PION_SIG_VERIFY_DEMAND=1 "$PIONC" build -o "$TMP_DIR/out9c/app.bin" \
  "$F9/consts.pion" "$F9/main.pion" 2>"$TMP_DIR/err9c" || { cat "$TMP_DIR/err9c" >&2; fail "cold fsum sig edit failed"; }
grep -q '^\[cas\] fsum=[^ ]* MISS ' "$TMP_DIR/err9c" || { cat "$TMP_DIR/err9c" >&2; fail "sig edit want MISS"; }
[ "$("$TMP_DIR/out9c/app.bin")" = "coldfsum=42" ] || fail "sig edit wrong output"
unit_recs_open "$CAS9"
n_fsig9_sig=$(ls "$CAS9.recs"/*.fsig "$CAS9.recs"/*.fsigh 2>/dev/null | wc -l | tr -d ' ')
[ "$n_fsig9_sig" -eq 0 ] || fail "sig edit on struct-literal const package unexpectedly escalated ($n_fsig9_sig .fsig/.fsigh)"
# Follow-up body edit in extra_sig must HIT Tier-1 fsum and still materialize 0 .fsig/.fsigh.
cat > "$F9/main.pion" <<'PION'
let K_ALIAS : Int = K_BASE
pub fn main(w : World) -> Unit {
  let _ = K_ATOM.fetch_add(1)
  K_MU.with_lock(fn(_xs : Array[Int]) -> Unit { () })
  io_println(w, "coldfsum=" + (K_SUM + K_SPAN.line).to_string())
}
pub fn extra_sig(x : Int) -> Int { x + 2 }
PION
env PION_CACHE_DIR="$CAS9" PION_CAS_TRACE=1 PION_SIG_VERIFY_DEMAND=1 "$PIONC" build -o "$TMP_DIR/out9d/app.bin" \
  "$F9/consts.pion" "$F9/main.pion" 2>"$TMP_DIR/err9d" || { cat "$TMP_DIR/err9d" >&2; fail "cold fsum body edit failed"; }
grep -q '^\[cas\] fsum=[^ ]* HIT ' "$TMP_DIR/err9d" || { cat "$TMP_DIR/err9d" >&2; fail "body edit after sig edit missed Tier-1 fsum"; }
unit_recs_open "$CAS9"
n_fsig9_body=$(ls "$CAS9.recs"/*.fsig "$CAS9.recs"/*.fsigh 2>/dev/null | wc -l | tr -d ' ')
[ "$n_fsig9_body" -eq 0 ] || fail "body edit after sig edit unexpectedly escalated ($n_fsig9_body .fsig/.fsigh)"

# Negative guard 1: local method on whitelisted builtin receiver (`Array::zzz`) stays fail-closed
F9S="$TMP_DIR/cold_fsum_shadow"
CAS9S="$TMP_DIR/cas_cold_fsum_shadow"
mkdir -p "$F9S" "$TMP_DIR/out9s1" "$TMP_DIR/out9s2"
cat > "$F9S/shadow.pion" <<'PION'
fn Array::zzz(x : Int) -> Int { x + 1 }
let S_VAL : Int = Array::zzz(9)
PION
cat > "$F9S/main.pion" <<'PION'
pub fn main(w : World) -> Unit {
  io_println(w, "shadow=" + S_VAL.to_string())
}
PION
env PION_CACHE_DIR="$CAS9S" PION_CAS_TRACE=1 "$PIONC" build -o "$TMP_DIR/out9s1/app.bin" \
  "$F9S/shadow.pion" "$F9S/main.pion" 2>"$TMP_DIR/err9s1" || { cat "$TMP_DIR/err9s1" >&2; fail "shadow cold build failed"; }
[ "$("$TMP_DIR/out9s1/app.bin")" = "shadow=10" ] || fail "shadow wrong output"
n_fsum9s=$(ls "$CAS9S"/usig/*.fsum 2>/dev/null | wc -l | tr -d ' ')
[ "$n_fsum9s" -eq 0 ] || fail "local builtin-receiver method const unexpectedly wrote cold .fsum ($n_fsum9s)"
env PION_CACHE_DIR="$CAS9S" PION_CAS_TRACE=1 PION_SIG_VERIFY_DEMAND=1 "$PIONC" build -o "$TMP_DIR/out9s2/app.bin" \
  "$F9S/shadow.pion" "$F9S/main.pion" 2>"$TMP_DIR/err9s2" || { cat "$TMP_DIR/err9s2" >&2; fail "shadow warm #1 failed"; }
grep -q '^\[cas\] fsum=[^ ]* MISS ' "$TMP_DIR/err9s2" || { cat "$TMP_DIR/err9s2" >&2; fail "shadow warm #1 should run full planner"; }

# Negative guard 2: indirect call (`pick@0`) and IIFE closure (`$cb_ci_*@0`) with ambiguous method body edit
# Must NEVER pre-record cold .fsum; editing pick's local receiver One -> Two must output 22 (not 0) and pass verify.
F9A="$TMP_DIR/cold_fsum_ambig"
CAS9A="$TMP_DIR/cas_cold_fsum_ambig"
mkdir -p "$F9A" "$TMP_DIR/out9a1" "$TMP_DIR/out9a2" "$TMP_DIR/out9a3"
cat > "$F9A/types.pion" <<'PION'
struct One { n : Int }
struct Two { n : Int }
fn One::get(self : One) -> Int { BEFORE + self.n }
fn Two::get(self : Two) -> Int { AFTER + self.n }
let BEFORE : Int = [11][0]
let A_IND : Int = (if true { pick } else { pick })()
let A_IIFE : Int = (fn() -> Int { let o = One::{ n: 0 }; o.get() })()
let AFTER : Int = [22][0]
PION
cat > "$F9A/pick.pion" <<'PION'
fn pick() -> Int {
  let v = One::{ n: 0 }
  v.get()
}
pub fn main(w : World) -> Unit {
  io_println(w, A_IND.to_string() + ":" + A_IIFE.to_string())
}
PION
env PION_CACHE_DIR="$CAS9A" PION_CAS_TRACE=1 "$PIONC" build -o "$TMP_DIR/out9a1/app.bin" \
  "$F9A/types.pion" "$F9A/pick.pion" 2>"$TMP_DIR/err9a1" || { cat "$TMP_DIR/err9a1" >&2; fail "ambig cold build failed"; }
[ "$("$TMP_DIR/out9a1/app.bin")" = "11:11" ] || fail "ambig cold output wrong: $("$TMP_DIR/out9a1/app.bin")"
n_fsum9a=$(ls "$CAS9A"/usig/*.fsum 2>/dev/null | wc -l | tr -d ' ')
[ "$n_fsum9a" -eq 0 ] || fail "indirect/IIFE const unexpectedly wrote cold .fsum ($n_fsum9a)"
cat > "$F9A/pick.pion" <<'PION'
fn pick() -> Int {
  let v = Two::{ n: 0 }
  v.get()
}
pub fn main(w : World) -> Unit {
  io_println(w, A_IND.to_string() + ":" + A_IIFE.to_string())
}
PION
env PION_CACHE_DIR="$CAS9A" PION_CAS_TRACE=1 "$PIONC" build -o "$TMP_DIR/out9a2/app.bin" \
  "$F9A/types.pion" "$F9A/pick.pion" 2>"$TMP_DIR/err9a2" || { cat "$TMP_DIR/err9a2" >&2; fail "ambig edit build failed"; }
[ "$("$TMP_DIR/out9a2/app.bin")" = "22:11" ] || fail "ambig edit output wrong (stale init order?): $("$TMP_DIR/out9a2/app.bin")"
env PION_CACHE_DIR="$CAS9A" PION_CAS_TRACE=1 PION_SIG_VERIFY_DEMAND=1 "$PIONC" build -o "$TMP_DIR/out9a3/app.bin" \
  "$F9A/types.pion" "$F9A/pick.pion" 2>"$TMP_DIR/err9a3" || { cat "$TMP_DIR/err9a3" >&2; fail "ambig verify build failed"; }
[ "$("$TMP_DIR/out9a3/app.bin")" = "22:11" ] || fail "ambig verify output wrong"

# Negative guard 3: an `equal` or `#into` function runs without being named, so the row of a const
# with a call only says that one may (`run?:`). Its file has no const of its own.
for kind in equal into; do
  F9U="$TMP_DIR/cold_fsum_$kind"
  CAS9U="$TMP_DIR/cas_cold_fsum_$kind"
  mkdir -p "$F9U" "$TMP_DIR/out9u1$kind" "$TMP_DIR/out9u2$kind"
  printf 'let U_ATOM : AtomicInt = AtomicInt::new(4)\nlet AFTER : Int = [22][0]\n' > "$F9U/consts.pion"
  if [ "$kind" = equal ]; then
    printf 'struct Box { n : Int }\nimpl Eq for Box { fn equal(self : Box, o : Box) -> Bool { self.n + AFTER == o.n + AFTER } }\n'
  else
    printf 'struct Box { n : Int }\n#into\nfn Box::of(n : Int) -> Box { Box::{ n: n + AFTER } }\n'
  fi > "$F9U/box.pion"
  printf 'pub fn main(w : World) -> Unit { io_println(w, "u=" + U_ATOM.load().to_string()) }\n' > "$F9U/main.pion"
  for n in 1 2; do
    env PION_CACHE_DIR="$CAS9U" PION_CAS_TRACE=1 PION_SIG_VERIFY_DEMAND=1 "$PIONC" build -o "$TMP_DIR/out9u$n$kind/app.bin" \
      "$F9U/consts.pion" "$F9U/box.pion" "$F9U/main.pion" 2>"$TMP_DIR/err9u" || { cat "$TMP_DIR/err9u" >&2; fail "$kind build $n failed"; }
    [ "$("$TMP_DIR/out9u$n$kind/app.bin")" = "u=4" ] || fail "$kind build $n wrong output"
    n_fsum9u=$(ls "$CAS9U"/usig/*.fsum 2>/dev/null | wc -l | tr -d ' ')
    [ "$n" -eq 2 ] || [ "$n_fsum9u" -eq 0 ] || fail "package with an unnamed $kind unexpectedly wrote cold .fsum ($n_fsum9u)"
  done
done
echo "  cold build pre-records .fsum (warm #1 HIT + PION_SIG_VERIFY_DEMAND=1) & builtin-shadow/indirect/IIFE/unnamed fail-closed (OK)"

echo "=== fsum/hstat/osha [10/14]: Tier-2 lazy .fsig catches cross-file body-only const cycle ==="
F10="$TMP_DIR/tier2_cycle_pkg"
CAS10="$TMP_DIR/cas_tier2_cycle"
mkdir -p "$F10" "$TMP_DIR/out10a" "$TMP_DIR/out10b" "$TMP_DIR/out10c"
cat > "$F10/consts.pion" <<'PION'
let K_FN : () -> Int = helper
let K_A : Int = K_FN()
PION
cat > "$F10/helper.pion" <<'PION'
fn helper() -> Int { 7 }
pub fn main(w : World) -> Unit {
  io_println(w, "t2=" + K_A.to_string())
}
PION
env PION_CACHE_DIR="$CAS10" PION_CAS_TRACE=1 "$PIONC" build -o "$TMP_DIR/out10a/app.bin" \
  "$F10/consts.pion" "$F10/helper.pion" 2>"$TMP_DIR/err10a" || { cat "$TMP_DIR/err10a" >&2; fail "tier2 cold failed"; }
[ "$("$TMP_DIR/out10a/app.bin")" = "t2=7" ] || fail "tier2 cold wrong output"
# The function alias must not be treated as a data-only chain.
unit_recs_open "$CAS10"
grep -q '^#cfalias K_FN|helper$' "$CAS10.recs"/*.sig || fail "missing callable alias"
# Cold build writes lite .sig only (no .fsig yet).
n_fsig10_cold=$(ls "$CAS10.recs"/*.fsig 2>/dev/null | wc -l | tr -d ' ')
[ "$n_fsig10_cold" -eq 0 ] || fail "tier2 cold build eagerly wrote $n_fsig10_cold .fsig files"
# Warm #1 escalates to Tier 2, materializes .fsig/.fsigh, and records fsum.
env PION_CACHE_DIR="$CAS10" PION_CAS_TRACE=1 "$PIONC" build -o "$TMP_DIR/out10b/app.bin" \
  "$F10/consts.pion" "$F10/helper.pion" 2>"$TMP_DIR/err10b" || { cat "$TMP_DIR/err10b" >&2; fail "tier2 warm #1 failed"; }
grep -q '^\[cas\] fsum=[^ ]* MISS ' "$TMP_DIR/err10b" || { cat "$TMP_DIR/err10b" >&2; fail "tier2 warm #1 want MISS"; }
unit_recs_open "$CAS10"
n_fsig10_w1=$(ls "$CAS10.recs"/*.fsig 2>/dev/null | wc -l | tr -d ' ')
[ "$n_fsig10_w1" -ge 1 ] || fail "tier2 warm #1 did not materialize .fsig"
# Warm #2 hits fsum directly via .fsigh (and trace key matches the Tier-2 .fsum file).
env PION_CACHE_DIR="$CAS10" PION_CAS_TRACE=1 PION_SIG_VERIFY_DEMAND=1 "$PIONC" build -o "$TMP_DIR/out10c/app.bin" \
  "$F10/consts.pion" "$F10/helper.pion" 2>"$TMP_DIR/err10c" || { cat "$TMP_DIR/err10c" >&2; fail "tier2 warm #2 failed"; }
grep -q '^\[cas\] fsum=[^ ]* HIT ' "$TMP_DIR/err10c" || { cat "$TMP_DIR/err10c" >&2; fail "tier2 warm #2 want HIT"; }
t2_fsum_base=$(basename "$(ls "$CAS10"/usig/*.fsum | head -n 1)" .fsum)
t2_key16=$(printf '%s' "$t2_fsum_base" | cut -c1-16)
grep -q "HIT key=$t2_key16" "$TMP_DIR/err10c" || { cat "$TMP_DIR/err10c" >&2; fail "tier2 HIT trace key mismatch (want $t2_key16)"; }
# Crash-recovery: delete .fsigh while keeping .fsig -> next build self-heals .fsigh, build after that HITS.
unit_recs_open "$CAS10"
rm -f "$CAS10.recs"/*.fsigh
unit_recs_close "$CAS10"
mkdir -p "$TMP_DIR/out10h1" "$TMP_DIR/out10h2"
env PION_CACHE_DIR="$CAS10" PION_CAS_TRACE=1 "$PIONC" build -o "$TMP_DIR/out10h1/app.bin" \
  "$F10/consts.pion" "$F10/helper.pion" 2>"$TMP_DIR/err10h1" || { cat "$TMP_DIR/err10h1" >&2; fail "tier2 fsigh self-heal build failed"; }
grep -q "MISS key=$t2_key16" "$TMP_DIR/err10h1" || { cat "$TMP_DIR/err10h1" >&2; fail "tier2 self-heal MISS trace key mismatch (want $t2_key16)"; }
unit_recs_open "$CAS10"
n_fsigh10_healed=$(ls "$CAS10.recs"/*.fsigh 2>/dev/null | wc -l | tr -d ' ')
[ "$n_fsigh10_healed" -ge 1 ] || fail "tier2 did not self-heal missing .fsigh"
env PION_CACHE_DIR="$CAS10" PION_CAS_TRACE=1 "$PIONC" build -o "$TMP_DIR/out10h2/app.bin" \
  "$F10/consts.pion" "$F10/helper.pion" 2>"$TMP_DIR/err10h2" || { cat "$TMP_DIR/err10h2" >&2; fail "tier2 post-heal build failed"; }
grep -q "HIT key=$t2_key16" "$TMP_DIR/err10h2" || { cat "$TMP_DIR/err10h2" >&2; fail "tier2 post-heal did not HIT fsum ($t2_key16)"; }
# Body-only edit in helper.pion introduces a const cycle (helper() -> K_A): must be caught!
cat > "$F10/helper.pion" <<'PION'
fn helper() -> Int { K_A }
pub fn main(w : World) -> Unit {
  io_println(w, "t2=" + K_A.to_string())
}
PION
set +e
env PION_CACHE_DIR="$CAS10" "$PIONC" build -o "$TMP_DIR/out10c/cyc.bin" \
  "$F10/consts.pion" "$F10/helper.pion" > "$TMP_DIR/err10d" 2>&1
rc10=$?
set -e
[ "$rc10" -ne 0 ] || fail "tier2 body-only const cycle edit unexpectedly succeeded"
grep -q 'E_CONST_CYCLE' "$TMP_DIR/err10d" || fail "tier2 cycle edit missing E_CONST_CYCLE: $(cat "$TMP_DIR/err10d")"
echo "  Tier-2 lazy .fsig: cold=0 .fsig -> warm#1 materialize -> warm#2 HIT -> body-only cycle caught (OK)"

echo "=== fsum/hstat/osha [11/14]: #thread_local package never records lite cold .fsum; sibling TL read invalidates ==="
for MODE in zero_const sigsafe_const; do
  F11="$TMP_DIR/tl_$MODE"
  CAS11="$TMP_DIR/cas11_$MODE"
  mkdir -p "$F11" "$TMP_DIR/out11_${MODE}_a" "$TMP_DIR/out11_${MODE}_b"
  EXTRA_CONST=""
  if [ "$MODE" = "sigsafe_const" ]; then
    EXTRA_CONST="pub let K_SAFE : Int = 7"
  fi
  cat > "$F11/c.pion" <<PION
pub struct BoxS { mut s : String }
$EXTRA_CONST
fn init_tl() -> Int { 42 }
#thread_local pub let SIB_TL : Int = init_tl()
PION
  cat > "$F11/b.pion" <<'PION'
pub fn sib_work() -> Int { 1 }
PION
  cat > "$F11/a.pion" <<'PION'
pub fn caller(h : BoxS) -> Int {
  let s = h.s
  let _ = sib_work()
  s.length()
}
pub fn main(w : World) -> Unit {
  let h = BoxS::{ s: "initial_long_heap_string_1234567890" }
  io_println(w, "tl=" + caller(h).to_string())
}
PION
  env PION_CACHE_DIR="$CAS11" PION_CAS_TRACE=1 "$PIONC" build -o "$TMP_DIR/out11_${MODE}_a/app.bin" \
    "$F11/a.pion" "$F11/b.pion" "$F11/c.pion" 2>"$TMP_DIR/err11_${MODE}_a" || { cat "$TMP_DIR/err11_${MODE}_a" >&2; fail "tl $MODE cold failed"; }
  [ "$("$TMP_DIR/out11_${MODE}_a/app.bin")" = "tl=35" ] || fail "tl $MODE cold wrong output"
  n_fsum11_cold=$(ls "$CAS11"/usig/*.fsum 2>/dev/null | wc -l | tr -d ' ')
  [ "$n_fsum11_cold" -eq 0 ] || fail "tl $MODE cold build recorded lite .fsum ($n_fsum11_cold)"
  # Body-only edit in b.pion adds a read of sibling #thread_local SIB_TL:
  # incremental build under PION_SIG_VERIFY_DEMAND=1 must escalate, invalidate sigs_hash, and match cold!
  cat > "$F11/b.pion" <<'PION'
pub fn sib_work() -> Int { SIB_TL }
PION
  env PION_CACHE_DIR="$CAS11" PION_SIG_VERIFY_DEMAND=1 PION_CAS_TRACE=1 "$PIONC" build -o "$TMP_DIR/out11_${MODE}_b/app.bin" \
    "$F11/a.pion" "$F11/b.pion" "$F11/c.pion" 2>"$TMP_DIR/err11_${MODE}_b" || { cat "$TMP_DIR/err11_${MODE}_b" >&2; fail "tl $MODE inc verify failed"; }
  grep -q '^\[cas\] fsum=[^ ]* MISS ' "$TMP_DIR/err11_${MODE}_b" || { cat "$TMP_DIR/err11_${MODE}_b" >&2; fail "tl $MODE inc want MISS"; }
  [ "$("$TMP_DIR/out11_${MODE}_b/app.bin")" = "tl=35" ] || fail "tl $MODE inc wrong output"
  # #686 dual-mode check on sigsafe_const: calling sib_work (which reads #thread_local SIB_TL)
  # during `let s = h.s` borrow must retain RC in default mode just like PION_J2_DISABLE=pir_borrow,
  # while switching default -> pir_borrow -> default in the same CAS uses a new unit and restores the same linked image.
  if [ "$MODE" = "sigsafe_const" ]; then
    CAS11_D="$TMP_DIR/cas11_dual"
    mkdir -p "$CAS11_D" "$TMP_DIR/out11_d1" "$TMP_DIR/out11_d2" "$TMP_DIR/out11_off"
    env PION_CACHE_DIR="$CAS11_D" PION_KEEP_NATIVE_SSA=1 PION_CAS_TRACE=1 "$PIONC" build --release \
      -o "$TMP_DIR/out11_d1/app.bin" "$F11/a.pion" "$F11/b.pion" "$F11/c.pion" 2>"$TMP_DIR/err11_d1"
    [ "$("$TMP_DIR/out11_d1/app.bin")" = "tl=35" ] || fail "tl dual def1 wrong output"
    K11_DEF1="$(cas_bin_trace_key MISS "$TMP_DIR/err11_d1")"
    [ -n "$K11_DEF1" ] || fail "tl dual def1 missing bin MISS key"
    find "$CAS11_D/ssa" -maxdepth 1 -name '*.ssa' 2>/dev/null | sort > "$TMP_DIR/ssa11_d1.list"
    [ -s "$TMP_DIR/ssa11_d1.list" ] || fail "tl dual def1 wrote no ssa/*.ssa"

    record_darwin_bin_hit "$CAS11_D" "$TMP_DIR/out11_hit/app.bin" "$K11_DEF1" "tl=35" \
      "$F11/a.pion" "$F11/b.pion" "$F11/c.pion"
    env PION_CACHE_DIR="$CAS11_D" PION_J2_DISABLE=pir_borrow PION_KEEP_NATIVE_SSA=1 PION_CAS_TRACE=1 "$PIONC" build --release \
      -o "$TMP_DIR/out11_off/app.bin" "$F11/a.pion" "$F11/b.pion" "$F11/c.pion" 2>"$TMP_DIR/err11_off"
    [ "$("$TMP_DIR/out11_off/app.bin")" = "tl=35" ] || fail "tl dual pir_borrow wrong output"
    # Under #686, default already fails closed on TLS-in-borrow, so pir_borrow compiles new unit
    # .ssa entries under j2dis=pir_borrow whose emitted .o bytes match default (bin may HIT K11_DEF1).
    find "$CAS11_D/ssa" -maxdepth 1 -name '*.ssa' 2>/dev/null | sort > "$TMP_DIR/ssa11_after_off.list"
    comm -13 "$TMP_DIR/ssa11_d1.list" "$TMP_DIR/ssa11_after_off.list" > "$TMP_DIR/ssa11_off.list"
    [ -s "$TMP_DIR/ssa11_off.list" ] || fail "tl dual pir_borrow wrote no new ssa/*.ssa"

    python3 -S - "$TMP_DIR/ssa11_d1.list" "$TMP_DIR/ssa11_off.list" <<'PY'
import re, sys
FN_RE = re.compile(r"(?m)^(?:export\s+)?function\b[^\n]*\$pion_fn_caller\([^\n]*\)\s*\{\n(.*?)\n\}(?:\n|$)", re.S)
def caller_rc(list_path):
    bodies = []
    for p in open(list_path, encoding="utf-8").read().splitlines():
        if not p:
            continue
        s = open(p, encoding="utf-8", errors="ignore").read()
        bodies.extend(FN_RE.findall(s))
    assert len(bodies) == 1, f"expected unique function def pion_fn_caller in {list_path}, found {len(bodies)}"
    body = bodies[0]
    return body.count("$pion_rc_inc("), body.count("$pion_rc_dec(")
d_inc, d_dec = caller_rc(sys.argv[1])
o_inc, o_dec = caller_rc(sys.argv[2])
assert d_inc >= 1 and d_dec >= 1, f"#686 TLS-in-borrow must retain RC in default mode: {d_inc}/{d_dec}"
assert (d_inc, d_dec) == (o_inc, o_dec), f"default vs pir_borrow caller RC mismatch: {d_inc}/{d_dec} vs {o_inc}/{o_dec}"
print(f"  #686 TLS-in-borrow dual-mode: caller rc_inc/dec def={d_inc}/{d_dec} == pir_borrow={o_inc}/{o_dec} (PASS)")
PY

    env PION_CACHE_DIR="$CAS11_D" PION_CAS_TRACE=1 "$PIONC" build --release \
      -o "$TMP_DIR/out11_d2/app.bin" "$F11/a.pion" "$F11/b.pion" "$F11/c.pion" 2>"$TMP_DIR/err11_d2"
    [ "$("$TMP_DIR/out11_d2/app.bin")" = "tl=35" ] || fail "tl dual switch-back wrong output"
    K11_DEF2="$(cas_bin_trace_key HIT "$TMP_DIR/err11_d2")"
    [ "$K11_DEF2" = "$K11_DEF1" ] || fail "tl dual switch-back did not HIT traced bin key ($K11_DEF2 vs $K11_DEF1)"
    same_bin_after_switch "$TMP_DIR/out11_d1/app.bin" "$TMP_DIR/out11_hit/app.bin" "$TMP_DIR/out11_d2/app.bin" || fail "tl dual switch-back binary differs"
  fi
done
echo "  #thread_local cold=0 .fsum -> sibling TL read edit MISS + PION_SIG_VERIFY_DEMAND=1 OK"

# Owned mutable-global writer markers (moved from [14/14] to balance e2e_pair).
# Each writer contributes its own global mark, even if another unit has
# already written the same table. Keep the array effect in both body variants.
echo "=== fsum/hstat/osha [14b/14]: owned mutable-global .peff markers ==="
MG="$TMP_DIR/owned"
mkdir -p "$MG"
cat > "$MG/a.pion" <<'PION'
let TABLE : FixedArray[Int] = [1]
pub fn main(w : World) -> Unit {
  let tmp : FixedArray[Int] = [0]
  left(tmp)
  right(tmp)
  io_println(w, TABLE[0].to_string())
}
PION
mg_writer() {
  printf 'pub fn %s(tmp : FixedArray[Int]) -> Unit { %s[0] = %s }\n' "$1" "$2" "$3" > "$MG/$1.pion"
}
mg_check() {
  for cache in warm "cold_$1"; do
    dst="$MG/$cache"
    mkdir -p "$dst"
    env PION_KEEP_NATIVE_SSA=1 PION_CACHE_DIR="$dst/cas" "$PIONC" build --release -o "$dst/app.bin" \
      "$MG/a.pion" "$MG/left.pion" "$MG/right.pion" || fail "global $1 $cache build"
    [ "$("$dst/app.bin")" = "$2" ] || fail "global $1 $cache output"
  done
  same_linked_image "$MG/warm/app.bin" "$dst/app.bin" || fail "global $1 warm != cold"
  unit_recs_open "$dst/cas"
  unit_recs_open "$MG/warm/cas"
  for f in "$dst/cas.recs"/*.peff "$dst/cas"/ssa/*.ssa; do
    cmp "$f" "$MG/warm/${f#"$dst/"}" || fail "global $1 warm != cold for $f"
  done
  count=$(grep -hFx '// @pion-mut-global TABLE' "$dst"/cas.recs/*.peff | wc -l | tr -d ' ')
  [ "$count" = "$3" ] || fail "global $1: found $count writers, want $3"
  if [ "$3" = 0 ]; then
    grep -Fq 'data $pion_const_TABLE = align 8 { l $__pion_imm_' "$dst"/cas/ssa/*.ssa || fail "global $1 static table"
  else
    grep -Fq 'data $pion_const_TABLE = align 8 { z 16 }' "$dst"/cas/ssa/*.ssa || fail "global $1 owned slot"
    grep -Fq 'call $pion_rc_mg_load(l $pion_const_TABLE)' "$dst"/cas/ssa/*.ssa || fail "global $1 owned read"
  fi
  echo "  global $1: $count writers, warm == cold (sidecars, SSA, linked image)"
}
mg_writer left TABLE 2
mg_writer right TABLE 3
mg_check both 3 2
mg_writer left tmp 2
mg_check right 3 1
# Repair a single damaged writer, then a missing reader, from the same inputs.
writer=$(grep -lFx '// @pion-mut-global TABLE' "$MG"/cold_right/cas.recs/*.peff)
printf 'peff1\n' > "$MG/warm/cas.recs/${writer##*/}"
unit_recs_close "$MG/warm/cas"
mg_check repaired 3 1
rm "$MG/warm/cas.recs/$(sha256_of "$MG/a.pion").peff"
unit_recs_close "$MG/warm/cas"
mg_check missing 3 1
mg_writer right tmp 3
mg_check neither 1 0
mg_writer left TABLE 2
mg_check left 2 1
mg_writer right TABLE 3
mg_check restored 3 2
}

checked_input_cases() {
echo "=== fsum/hstat/osha [12/14]: type-checked input sets for C exports and thread boundaries ==="
# Legal body-only versions keep the package signature, so units built in
# different builds can all hit for a combination never checked as a whole.
# The `fsum:` tcset record (compiler + pkg + ordered path/source hashes) must
# exist before such a build links: a missing or damaged record means a full
# type check (same verdict as a cold `pionc check`) and a re-record.
# Compare every diagnostic's file, line, column, code and message as JSON.
# Keep duplicates and unescape quotes in messages before comparing.
compare_diags() {
  python3 -S - "$@" <<'PY'
import json, sys

def rows(path):
    out = []
    for line in open(path, encoding="utf-8", errors="replace"):
        line = line.strip()
        if not line.startswith("{"):
            continue
        try:
            doc = json.loads(line)
        except ValueError:
            continue
        if isinstance(doc, dict) and isinstance(doc.get("diagnostics"), list):
            for d in doc["diagnostics"]:
                out.append(tuple(str(d.get(k, "")) for k in ("file", "line", "col", "code", "message")))
    return sorted(out)

warm, cold, code = rows(sys.argv[1]), rows(sys.argv[2]), sys.argv[3]
if not warm or warm != cold or not any(r[3] == code for r in warm):
    print("warm:", warm, file=sys.stderr)
    print("cold:", cold, file=sys.stderr)
    sys.exit(1)
PY
}
published_unit() {
  unit_hash=$(sha256_of "$2")
  unit_recs_open "$1"
  set -- "$1.recs/$unit_hash.sig"
  [ -f "$1" ] && [ -f "${1%.sig}.stub" ] && [ -f "${1%.sig}.sigh" ] &&
    [ "$(cat "${1%.sig}.sigh")" = "$(sha256_of "$1")" ] || fail "$lbl: missing or inconsistent unit metadata for $unit_hash"
}
unpublished_unit() {
  unit_recs_open "$1"
  for path in "$1.recs/$(sha256_of "$2")".*; do
    [ ! -e "$path" ] || fail "$lbl: failed type check published $path"
  done
}
clean_usigs() {
  grep -q '^\[cas\] usig=[^ ]* dirty=0$' "$1" || { cat "$1" >&2; fail "$lbl: dirty usig"; }
}
for MODE in plain any_thread; do
  F12="$TMP_DIR/tcset_$MODE"
  CAS12="$TMP_DIR/cas12_$MODE"
  mkdir -p "$F12"
  ATTR=""
  [ "$MODE" = any_thread ] && ATTR="#any_thread"
  ver_e() {
    printf '%s\npub extern "C" fn ex_entry(k : Int) -> Int = "pion_tcset_entry" {\n  %s\n}\n' "$ATTR" "$1" > "$F12/e.pion"
  }
  ver_h() {
    printf 'pub fn helper() -> Int {\n  %s\n}\n' "$1" > "$F12/h.pion"
  }
  # `spawn` -> plain wrapper -> the local bodied export, in both modes.
  cat > "$F12/m.pion" <<'PION'
let LOG : Array[Int] = []
fn wrap() -> Int { unsafe { ex_entry(1) } }
pub fn main(w : World) -> Unit {
  LOG.push(1)
  scope(w, fn(s : Scope) -> Unit {
    spawn(s, fn() -> Unit { let _ = wrap() })
  })
  io_println(w, "r=" + unsafe { ex_entry(3) }.to_string() + "," + LOG.length().to_string())
}
PION
  N12=0
  # b12 <label> [env...]: incremental build of the current sources; stderr in err12.
  b12() {
    lbl="$1"
    shift
    N12=$((N12 + 1))
    mkdir -p "$TMP_DIR/out12_${MODE}_$N12"
    BIN12="$TMP_DIR/out12_${MODE}_$N12/app.bin"
    set +e
    env PION_CACHE_DIR="$CAS12" PION_CAS_TRACE=1 "$@" "$PIONC" build --diag-compile="$TMP_DIR/d12.json" -o "$BIN12" \
      "$F12/e.pion" "$F12/h.pion" "$F12/m.pion" > "$TMP_DIR/err12" 2>&1
    RC12=$?
    set -e
  }
  ok12() {
    [ "$RC12" -eq 0 ] || { cat "$TMP_DIR/err12" >&2; fail "tcset $MODE $lbl: build failed"; }
    got=$("$BIN12") || fail "tcset $MODE $lbl: run failed"
    [ "$got" = "$1" ] || fail "tcset $MODE $lbl: output '$got', want '$1'"
  }
  want12() {
    if [ "$1" = none ]; then
      if grep -q '^\[cas\] tcset=' "$TMP_DIR/err12"; then cat "$TMP_DIR/err12" >&2; fail "tcset $MODE $lbl: unexpected tcset lookup"; fi
    else
      grep -q "^\[cas\] tcset=[^ ]* $1 " "$TMP_DIR/err12" || { cat "$TMP_DIR/err12" >&2; fail "tcset $MODE $lbl: want tcset $1"; }
    fi
  }
  no12() {
    if grep -q "^\[cas\] tcset=[^ ]* $1 " "$TMP_DIR/err12"; then cat "$TMP_DIR/err12" >&2; fail "tcset $MODE $lbl: unexpected tcset $1"; fi
  }
  hits12() {
    tr ',' '\n' < "$TMP_DIR/d12.json" | grep -q "\"hit\":$1\$" || { cat "$TMP_DIR/d12.json" >&2; fail "tcset $MODE $lbl: want $1 unit hits"; }
  }
  # cold check verdict of the current sources (fresh cache)
  cold_check() {
    rm -rf "$TMP_DIR/cold12"
    set +e
    env PION_CACHE_DIR="$TMP_DIR/cold12" "$PIONC" check "$F12/e.pion" "$F12/h.pion" "$F12/m.pion" > "$TMP_DIR/chk12" 2>&1
    CRC=$?
    set -e
    if [ "$1" = ok ]; then
      [ "$CRC" -eq 0 ] || { cat "$TMP_DIR/chk12" >&2; fail "tcset $MODE $lbl: cold check failed"; }
    else
      [ "$CRC" -ne 0 ] && grep -q "\"code\":\"$1\"" "$TMP_DIR/chk12" || { cat "$TMP_DIR/chk12" >&2; fail "tcset $MODE $lbl: cold check want $1"; }
    fi
  }
  tcset_files() {
    grep -l '^tcset-ok-v1$' "$CAS12"/usig/*.fsum 2>/dev/null || true
  }

  ver_e 'k + helper()'; ver_h '1'
  b12 "cold X1Y1"; ok12 "r=4,1"; want12 RECORD; cold_check ok
  [ -n "$(tcset_files)" ] || fail "tcset $MODE: cold build recorded no tcset"
  b12 "no-op X1Y1"; ok12 "r=4,1"; want12 HIT; no12 RECORD; hits12 3
  ver_h '2'
  b12 "partial X2Y1"; ok12 "r=5,1"; want12 MISS; want12 RECORD; cold_check ok
  ver_h '1'; ver_e 'k * 2 + helper()'
  b12 "partial X1Y2"; ok12 "r=7,1"; want12 MISS; want12 RECORD; cold_check ok
  published_unit "$CAS12" "$F12/e.pion"
  # X2 (built with Y1) + Y2 (built with X1): every unit hits, the set is new.
  ver_h '2'
  b12 "all-hit recombined X2Y2"; ok12 "r=8,1"; hits12 3; want12 MISS; want12 RECORD; cold_check ok
  clean_usigs "$TMP_DIR/err12"
  b12 "all-hit X2Y2 again"; ok12 "r=8,1"; hits12 3; want12 HIT; no12 RECORD
  tcset_files | while IFS= read -r f; do printf 'tcset-ok-v1\nnot-this-key\n' > "$f"; done
  b12 "damaged record"; ok12 "r=8,1"; hits12 3; want12 MISS; want12 RECORD
  b12 "repaired record"; ok12 "r=8,1"; want12 HIT
  tcset_files | while IFS= read -r f; do rm -f "$f"; done
  b12 "lost record"; ok12 "r=8,1"; hits12 3; want12 MISS; want12 RECORD
  b12 "forced full (fallback)" PION_SIG_FORCE_FULL=1; ok12 "r=8,1"; want12 MISS
  # The existing E_NOT_SEND regression: a helper reaching the mutable `LOG`,
  # through the `#any_thread` entry or through `spawn` -> `wrap()` -> the
  # plain export. Warm (incremental) and cold diagnostics must agree.
  ver_h 'LOG.length()'
  for R in 1 2; do
    b12 "helper reaches LOG #$R"
    [ "$RC12" -ne 0 ] && grep -q '"code":"E_NOT_SEND"' "$TMP_DIR/err12" || { cat "$TMP_DIR/err12" >&2; fail "tcset $MODE #$R: want E_NOT_SEND"; }
    no12 RECORD
    unpublished_unit "$CAS12" "$F12/h.pion"
    cold_check E_NOT_SEND
    compare_diags "$TMP_DIR/err12" "$TMP_DIR/chk12" E_NOT_SEND || fail "tcset $MODE #$R: warm diagnostics differ from cold"
  done
  # Back to a checked version: reuse without a new check.
  ver_h '2'
  b12 "revert to X2Y2"; ok12 "r=8,1"; hits12 3; want12 HIT; no12 RECORD
  echo "  $MODE: cold RECORD -> no-op HIT -> partial/recombined all-hit MISS+full check+RECORD -> HIT; damaged/lost -> re-check; spawn->wrapper->export E_NOT_SEND warm == cold (OK)"
done

# No C export or generic body. Keep syntactic effects stable: the writer
# changes a global index read to a store and the reader switches tables.
# Only one combination of the three units crosses a boundary with a mutable table.
reader12() {
  printf 'let TABLE : Array[Int] = [1]\nlet OTHER : Array[Int] = [17]\nfn read_table() -> Int { %s }\n' "$1" > "$F12/e.pion"
}
writer12() {
  printf 'fn update_table() -> Unit { %s }\n' "$1" > "$F12/h.pion"
}
caller12() {
  if [ "$MODE" = spawn ]; then
    boundary="scope(w, fn(s : Scope) -> Unit { spawn(s, fn() -> Unit { let _ = $1() }) })"
  else
    boundary="let _ = Mutex::new(fn() -> Unit { let _ = $1() })"
  fi
  cat > "$F12/m.pion" <<PION
fn idle() -> Int { 0 }
pub fn main(w : World) -> Unit {
  update_table()
  $boundary
  io_println(w, read_table().to_string())
}
PION
}
artifacts12() {
  unit_recs_open "$CAS12"
  { tcset_files; find "$CAS12/obj" -type f -name '*.o'; find "$CAS12.recs" -name '*.objs' -o -name '*.peff'; } | sort
}
reject12() {
  artifacts12 > "$TMP_DIR/before12"
  if env PION_CACHE_DIR="$TMP_DIR/cold_${MODE}_$1" "$PIONC" build -o "$TMP_DIR/cold_${MODE}_$1.bin" \
    "$F12/e.pion" "$F12/h.pion" "$F12/m.pion" > "$TMP_DIR/chk12" 2>&1; then
    fail "$MODE $1: cold build accepted mutable table"
  fi
  for R in 1 2; do
    b12 "$MODE $1 #$R"
    [ "$RC12" -ne 0 ] && [ ! -f "$BIN12" ] || fail "$lbl: warm build accepted mutable table"
    want12 MISS; no12 RECORD
    compare_diags "$TMP_DIR/err12" "$TMP_DIR/chk12" E_NOT_SEND || fail "$lbl: diagnostics differ"
    artifacts12 > "$TMP_DIR/after12"
    cmp "$TMP_DIR/before12" "$TMP_DIR/after12" || fail "$lbl: published a check record or object"
    if [ "$1" = writer ]; then unpublished_unit "$CAS12" "$F12/h.pion"; else clean_usigs "$TMP_DIR/err12"; fi
  done
}
for MODE in spawn mutex; do
  F12="$TMP_DIR/tcset_$MODE"
  CAS12="$TMP_DIR/cas12_$MODE"
  mkdir -p "$F12"
  reader12 'TABLE[0]'; writer12 'let _ = TABLE[0]'; caller12 read_table
  b12 "$MODE read-only"; ok12 1; want12 none
  b12 "$MODE warm" PION_SIG_VERIFY_DEMAND=1; ok12 1; want12 none; hits12 3
  writer12 'TABLE[0] = 2'
  reject12 writer
  reader12 'OTHER[0]'
  b12 "$MODE independent reader"; ok12 17; want12 MISS; want12 RECORD
  reader12 'TABLE[0]'; caller12 idle
  b12 "$MODE idle"; ok12 2; want12 MISS; want12 RECORD
  caller12 read_table
  reject12 recombined
  caller12 idle
  b12 "$MODE revert"; ok12 2; want12 HIT; no12 RECORD; hits12 3
  echo "  $MODE: writer edit and recombined clean units E_NOT_SEND twice == cold, no new record, sidecar or object, revert 3/3 (OK)"
done

# A class-2 declaration needs no private writer. Its whole-source record
# must coexist with the generic record, including on the cold build.
MODE=generic_boundary
F12="$TMP_DIR/tcset_$MODE"
CAS12="$TMP_DIR/cas12_$MODE"
mkdir -p "$F12"
printf 'pub let PUBLIC_TABLE : Array[Int] = [1]\n' > "$F12/e.pion"
printf 'fn gid[T](x : T) -> T { x }\n' > "$F12/h.pion"
cat > "$F12/m.pion" <<'PION'
pub fn main(w : World) -> Unit {
  let _ = Mutex::new(1)
  io_println(w, gid(4).to_string())
}
PION
b12 "generic and boundary cold"; ok12 4; want12 RECORD
[ "$(tcset_files | wc -l | tr -d ' ')" = 2 ] || fail "expected generic and full records"
b12 "generic and boundary warm"; ok12 4; no12 RECORD; hits12 3
[ "$(grep -c '^\[cas\] tcset=[^ ]* HIT ' "$TMP_DIR/err12")" = 2 ] || fail "expected both record hits"
echo "  class-2 declaration and Mutex.new: generic and full records both hit (OK)"

echo "=== fsum/hstat/osha [13/14]: generic packages reuse cached units only for a checked generic input set ==="
# No C export: units with generic bodies (`#generic-body`) form the set, under
# the whole package signature hash. Only ordinary finite generic code here.
F13="$TMP_DIR/tcset_gen"
CAS13="$TMP_DIR/cas13"
mkdir -p "$F13"
ver_g() {
  printf 'pub fn gwalk[T](n : Int, x : T) -> Int {\n  if n <= 0 { gbase(x) } else { gwalk(n - 1, x) + %s }\n}\npub fn gbase[U](u : U) -> Int { 1 }\n' "$1" > "$F13/g.pion"
}
ver_i() {
  printf 'pub struct Bx[T] { v : T }\nimpl[T] Eq for Bx[T] { fn equal(self : Bx[T], other : Bx[T]) -> Bool { gbase(self.v) == %s } }\npub fn Bx::twice[T, V](self : Bx[T], w : V) -> Int { gbase(w) * %s }\n' "$1" "$1" > "$F13/i.pion"
}
ver_h() {
  printf 'pub fn helper() -> Int {\n  %s\n}\n%b' "$1" "$2" > "$F13/h.pion"
}
cat > "$F13/m.pion" <<'PION'
pub fn main(w : World) -> Unit {
  let b = Bx::{ v: 7 }
  let e = if b == b { 1 } else { 0 }
  io_println(w, "r=" + (gwalk(2, "s") + e + b.twice(1) + helper()).to_string())
}
PION
N13=0
b13() {
  lbl="$1"
  shift
  N13=$((N13 + 1))
  mkdir -p "$TMP_DIR/out13_$N13"
  BIN13="$TMP_DIR/out13_$N13/app.bin"
  set +e
  env PION_CACHE_DIR="$CAS13" PION_CAS_TRACE=1 "$@" "$PIONC" build --diag-compile="$TMP_DIR/d13.json" -o "$BIN13" \
    "$F13/g.pion" "$F13/i.pion" "$F13/h.pion" "$F13/m.pion" > "$TMP_DIR/err13" 2>&1
  RC13=$?
  set -e
  echo "    $lbl"
}
ok13() {
  [ "$RC13" -eq 0 ] || { cat "$TMP_DIR/err13" >&2; fail "gen tcset $lbl: build failed"; }
  got=$("$BIN13") || fail "gen tcset $lbl: run failed"
  [ "$got" = "$1" ] || fail "gen tcset $lbl: output '$got', want '$1'"
}
want13() {
  grep -q "^\[cas\] tcset=[^ ]* $1 " "$TMP_DIR/err13" || { cat "$TMP_DIR/err13" >&2; fail "gen tcset $lbl: want tcset $1"; }
}
no13() {
  if grep -q "^\[cas\] tcset=[^ ]* $1 " "$TMP_DIR/err13"; then cat "$TMP_DIR/err13" >&2; fail "gen tcset $lbl: unexpected tcset $1"; fi
}
hits13() {
  tr ',' '\n' < "$TMP_DIR/d13.json" | grep -q "\"hit\":$1\$" || { cat "$TMP_DIR/d13.json" >&2; fail "gen tcset $lbl: want $1 unit hits"; }
}
clean13() {
  clean_usigs "$TMP_DIR/err13"
}
gen_files() {
  grep -l '^tcset-ok-v1$' "$CAS13"/usig/*.fsum 2>/dev/null || true
}
# r = gwalk(2,"s") + (b == b) + twice + helper = (2*G + 1) + (I == 1 ? 1 : 0) + I + H
ver_g 1; ver_i 1; ver_h '1' ''
b13 "cold G1I1"; ok13 "r=6"; want13 RECORD
[ -n "$(gen_files)" ] || fail "gen tcset: cold build recorded no tcset"
b13 "no-op"; ok13 "r=6"; want13 HIT; no13 RECORD; hits13 4
summary13=$(grep -l '^fsum4$' "$CAS13"/usig/*.fsum)
cp "$summary13" "$TMP_DIR/orig13"
sed '/^g /s/,[0-9][0-9]*:/,4:/' "$TMP_DIR/orig13" > "$summary13"
gen_files | while IFS= read -r file; do rm -f "$file"; done
b13 "out-of-range generic unit"; ok13 "r=6"; want13 MISS; want13 RECORD; hits13 4
grep -q '^\[cas\] fsum=[^ ]* MISS ' "$TMP_DIR/err13" && cmp "$summary13" "$TMP_DIR/orig13" || fail "$lbl: did not repair fsum"
b13 "repaired generic index" PION_SIG_VERIFY_DEMAND=1; ok13 "r=6"; want13 HIT; no13 RECORD; clean13
grep -q '^\[cas\] fsum=[^ ]* HIT ' "$TMP_DIR/err13" || fail "$lbl: fsum not reused"
ver_h '5' ''
b13 "non-generic body edit"; ok13 "r=10"; want13 HIT; no13 RECORD; hits13 3
ver_h '5' 'pub fn extra() -> Int { 0 }\n'
b13 "non-generic signature edit"; ok13 "r=10"; want13 MISS; want13 RECORD
ver_h '5' ''
b13 "signature back"; ok13 "r=10"; want13 HIT; no13 RECORD
ver_g 2
b13 "generic fn body G2I1"; ok13 "r=12"; want13 MISS; want13 RECORD
published_unit "$CAS13" "$F13/g.pion"
b13 "generic fn G2I1 again"; ok13 "r=12"; want13 HIT; hits13 4; clean13
ver_g 1; ver_i 2
b13 "generic impl/method body G1I2"; ok13 "r=10"; want13 MISS; want13 RECORD
published_unit "$CAS13" "$F13/i.pion"
# G2 (built with I1) + I2 (built with G1): unit objects carry the generic set,
# so a recombination never reuses a unit built against other generic bodies.
ver_g 2
b13 "recombined G2I2"; ok13 "r=12"; hits13 0; want13 MISS; want13 RECORD
b13 "G2I2 again"; ok13 "r=12"; hits13 4; want13 HIT; no13 RECORD
# Every unit hits but the set's record is damaged or lost: check, re-record.
gen_files | while IFS= read -r f; do printf 'tcset-ok-v1\nnot-this-key\n' > "$f"; done
b13 "all-hit damaged record"; ok13 "r=12"; hits13 4; want13 MISS; want13 RECORD
b13 "all-hit repaired record"; ok13 "r=12"; hits13 4; want13 HIT; no13 RECORD
gen_files | while IFS= read -r f; do rm -f "$f"; done
b13 "all-hit lost record"; ok13 "r=12"; hits13 4; want13 MISS; want13 RECORD
b13 "forced full" PION_SIG_FORCE_FULL=1; ok13 "r=12"; want13 MISS
b13 "after forced full"; ok13 "r=12"; want13 HIT
# G2 -> G1: objects of the earlier G1I2 set are reused and the output follows
# the body; its record went with "lost record" above, so it is checked again.
ver_g 1
b13 "generic body back G2->G1"; ok13 "r=10"; want13 MISS; want13 RECORD; hits13 4
ver_g 2
b13 "generic body again G1->G2"; ok13 "r=12"; want13 HIT; hits13 4
# Every incremental output above equals a cold build of the same sources.
rm -rf "$TMP_DIR/cas13cold"
env PION_CACHE_DIR="$TMP_DIR/cas13cold" "$PIONC" build -o "$TMP_DIR/out13_cold.bin" "$F13/g.pion" "$F13/i.pion" "$F13/h.pion" "$F13/m.pion" >/dev/null 2>&1 || fail "gen tcset cold build failed"
[ "$("$TMP_DIR/out13_cold.bin")" = "r=12" ] || fail "gen tcset cold output differs"
# Objects are keyed by each generic unit's generic-body digest: a plain
# function edited inside a generic file keeps the tcset, but must still be
# checked before its unit alone is re-emitted. Code-generation
# positions inside generic bodies follow line moves exactly as a cold build.
F13P="$TMP_DIR/tcset_gen_pos"
CAS13P="$TMP_DIR/cas13p"
mkdir -p "$F13P"
gp_file() { # <lines above gchk> <tail plain fn body>
  { i=0; while [ "$i" -lt "$1" ]; do echo "// pad $i"; i=$((i + 1)); done
    printf 'pub fn gchk[T](n : Int, x : T) -> Int {\n  if n == 99 { panic() }\n  n + 1\n}\npub fn plain_in_g(n : Int) -> Int { n + %s }\n' "$2"; } > "$F13P/g.pion"
}
printf 'pub fn hp() -> Int { 2 }\n' > "$F13P/h.pion"
printf 'pub fn main(w : World) -> Unit {\n  io_println(w, "p=" + (gchk(1, "s") + plain_in_g(0) + hp()).to_string())\n  let _ = gchk(99, 0)\n}\n' > "$F13P/m.pion"
bp() { # <label> <cas> [flags...]
  lbl="$1"; c="$2"; shift 2
  set +e
  env PION_CACHE_DIR="$c" PION_CAS_TRACE=1 "$PIONC" build "$@" --diag-compile="$TMP_DIR/d13.json" -o "$TMP_DIR/out13p.bin" \
    "$F13P/g.pion" "$F13P/h.pion" "$F13P/m.pion" > "$TMP_DIR/err13" 2>&1
  RC13=$?
  set -e
  [ "$RC13" -eq 0 ] || { cat "$TMP_DIR/err13" >&2; fail "gen pos $lbl: build failed"; }
  set +e
  POUT=$("$TMP_DIR/out13p.bin" 2>&1)
  set -e
}
pline() { printf '%s\n' "$POUT" | sed -n -E 's/.*panic at [^ ]*g\.pion:([0-9]+).*/\1/p' | head -n 1; }
want_pline() { # <expected line>
  got=$(pline)
  [ "$got" = "$1" ] || { printf '%s\n' "$POUT" >&2; fail "gen pos $lbl: panic line '$got', want '$1'"; }
  printf '%s\n' "$POUT" | grep -q "^p=$2\$" || { printf '%s\n' "$POUT" >&2; fail "gen pos $lbl: want p=$2"; }
}
cold_pline() { # same sources through a fresh cache
  rm -rf "$TMP_DIR/cas13pc"
  bp "$lbl (cold)" "$TMP_DIR/cas13pc"
}
gp_file 0 1
bp "pos cold" "$CAS13P"; want_pline 2 5
gp_file 0 5
bp "plain fn in generic file" "$CAS13P"; want_pline 2 9; want13 HIT; no13 RECORD; hits13 2
bp "plain fn in generic file again" "$CAS13P"; want_pline 2 9; want13 HIT; hits13 3
# An ordinary type error in that same file must fail on each reuse of the
# generic check record, with cold diagnostics and no new object or manifest.
gp_file 0 true
if env PION_CACHE_DIR="$TMP_DIR/cas13bad" "$PIONC" check "$F13P/g.pion" "$F13P/h.pion" "$F13P/m.pion" > "$TMP_DIR/chk13" 2>&1; then
  fail "gen pos: cold check accepted n + true"
fi
unit_recs_open "$CAS13P"
find "$CAS13P/obj" "$CAS13P.recs" -name '*.objs' -o -name '*.o' | sort > "$TMP_DIR/before13"
for R in 1 2; do
  lbl="ordinary type error in generic file #$R"
  if env PION_CACHE_DIR="$CAS13P" PION_CAS_TRACE=1 "$PIONC" build -o "$TMP_DIR/bad13_$R" \
    "$F13P/g.pion" "$F13P/h.pion" "$F13P/m.pion" > "$TMP_DIR/err13" 2>&1; then
    fail "gen pos $lbl: build accepted n + true"
  fi
  want13 HIT; no13 RECORD
  unpublished_unit "$CAS13P" "$F13P/g.pion"
  compare_diags "$TMP_DIR/err13" "$TMP_DIR/chk13" E_TYPE_MISMATCH || fail "gen pos $lbl: warm diagnostics differ from cold"
  unit_recs_open "$CAS13P"
find "$CAS13P/obj" "$CAS13P.recs" -name '*.objs' -o -name '*.o' | sort > "$TMP_DIR/after13"
  cmp "$TMP_DIR/before13" "$TMP_DIR/after13" && [ ! -f "$TMP_DIR/bad13_$R" ] || fail "gen pos $lbl: emitted an artifact"
done
gp_file 0 5
bp "restore checked ordinary body" "$CAS13P"; want_pline 2 9; want13 HIT; hits13 3
echo "    mixed file: ordinary body edit tcset HIT (2/3 units hit), E_TYPE_MISMATCH twice == cold, no new object or manifest, revert 3/3 (OK)"
gp_file 0 5; printf '// a comment below the generics\n' >> "$F13P/g.pion"
bp "comment appended below generics" "$CAS13P"; want_pline 2 9; hits13 2
gp_file 3 5
bp "generic panic line moved" "$CAS13P"; want_pline 5 9; want13 MISS; want13 RECORD; hits13 0
cold_pline; want_pline 5 9
printf '// caller edit\n' >> "$F13P/m.pion"
bp "caller edit" "$CAS13P"; want_pline 5 9; want13 HIT; hits13 2
bp "caller reuse" "$CAS13P"; want_pline 5 9; want13 HIT; hits13 3; clean13
cold_pline; want_pline 5 9
PROF_RT="${PION_RT_PROF_LIB:-}"
if [ -z "$PROF_RT" ]; then
  for cand in "$(dirname -- "$PIONC")/libpionrt_prof.a" "$(dirname -- "$PIONC")/../lib/libpionrt_prof.a"; do
    if [ -s "$cand" ]; then PROF_RT="$cand"; break; fi
  done
fi
prof13() {
  env -u PION_RT_LIB ${PROF_RT:+PION_RT_PROF_LIB="$PROF_RT"} PION_CACHE_DIR="$CAS13P" PION_CAS_TRACE=1 "$PIONC" build --profile="$1" --diag-compile="$TMP_DIR/d13.json" -o "$TMP_DIR/out13prof" "$F13P/g.pion" "$F13P/h.pion" "$F13P/m.pion" > "$TMP_DIR/err13" 2>&1
}
symbols13() {
  awk -F '\t' -v decl="$1" -v clo="$2" '
    $5 ~ /g\.pion$/ && $2 == "gchk" && $3 == "mono" { if ($6 != decl) exit 1; found++ }
    $5 ~ /g\.pion$/ && $3 == "closure" { if ($6 != clo) exit 1; closures++ }
    END { if (!found || (clo && !closures)) exit 1 }
  ' "$TMP_DIR/out13prof.syms" || { cat "$TMP_DIR/out13prof.syms" >&2; fail "$lbl: stale .syms"; }
  echo "    $lbl: gchk line $1, closure line $2 (0 if absent)"
}
bp "release before profile" "$CAS13P" --release; want_pline 5 9
unit_recs_open "$CAS13P"
find "$CAS13P.recs" -name '*.objs' | sort > "$TMP_DIR/release13"
set +e
prof13 alloc
prc=$?
set -e
if [ "$prc" -ne 0 ] && [ -z "$PROF_RT" ] && grep -q 'E_PROFILE_RT_MISSING' "$TMP_DIR/err13"; then
  echo "    --profile: SKIP (no profiling runtime)"
elif [ "$prc" -ne 0 ]; then
  cat "$TMP_DIR/err13" >&2; fail "gen pos: --profile build failed"
else
  lbl="release to alloc"; want13 HIT; hits13 0; symbols13 4 0
  grep -q '"profile_syms_missing":3' "$TMP_DIR/d13.json" || { cat "$TMP_DIR/d13.json" >&2; fail "$lbl: wrong miss reason"; }
  unit_recs_open "$CAS13P"
find "$CAS13P.recs" -name '*.objs' | sort > "$TMP_DIR/alloc13"
  cmp "$TMP_DIR/release13" "$TMP_DIR/alloc13" || fail "$lbl: object keys differ"
  printf '// another comment below the generics\n' >> "$F13P/g.pion"
  lbl="profile after a comment append"; prof13 alloc; want13 HIT; no13 RECORD; hits13 2; symbols13 4 0
  lbl="alloc to cpu"; prof13 cpu; hits13 3; symbols13 4 0
  bp "profile to release" "$CAS13P" --release; want_pline 5 9; hits13 3
  printf 'pub fn main(w : World) -> Unit {\n  let add = gchk(1, "s")\n  io_println(w, add().to_string())\n}\n' > "$F13P/m.pion"
  for lines in '1 4' '2 4' '2 5'; do
    set -- $lines
    awk -v decl="$1" -v clo="$2" 'BEGIN {
      for (line=1; line<decl; line++) print ""
      print "pub fn gchk[T](n : Int, x : T) -> () -> Int {"
      for (line=decl+1; line<clo; line++) print ""
      print "  fn() -> Int { n + 1 }\n}"
    }' > "$F13P/g.pion"
    lbl="profile declaration $1 closure $2"; prof13 alloc; want13 MISS; want13 RECORD; hits13 0; symbols13 "$1" "$2"
  done
  echo "    release/alloc/cpu share keys; missing symbols regenerated, declaration and closure moves refresh .syms (OK)"
fi
# Generic + bodied C export: the tcset is the whole-package set, unit objects
# still mix in only the generic set (a plain-file edit re-emits one unit).
F13X="$TMP_DIR/tcset_gen_cexport"
CAS13X="$TMP_DIR/cas13x"
mkdir -p "$F13X"
ver_xg() {
  printf 'pub fn gid[T](n : Int, x : T) -> Int { n * %s }\n' "$1" > "$F13X/g.pion"
}
ver_xh() {
  printf 'pub fn hx() -> Int {\n  %s\n}\n' "$1" > "$F13X/h.pion"
}
printf 'pub extern "C" fn gx_entry(k : Int) -> Int = "pion_gx_entry" {\n  k + gid(1, "e")\n}\n' > "$F13X/e.pion"
printf 'pub fn main(w : World) -> Unit {\n  io_println(w, "x=" + (unsafe { gx_entry(3) } + gid(2, 0) + hx()).to_string())\n}\n' > "$F13X/m.pion"
bx() {
  lbl="$1"
  set +e
  env PION_CACHE_DIR="$CAS13X" PION_CAS_TRACE=1 "$PIONC" build --diag-compile="$TMP_DIR/d13.json" -o "$TMP_DIR/out13x.bin" \
    "$F13X/e.pion" "$F13X/g.pion" "$F13X/h.pion" "$F13X/m.pion" > "$TMP_DIR/err13" 2>&1
  RC13=$?
  set -e
  BIN13="$TMP_DIR/out13x.bin"
}
# x = 3 + G + 2*G + H
ver_xg 1; ver_xh 1
bx "cexport cold"; ok13 "x=7"; want13 RECORD
bx "cexport no-op"; ok13 "x=7"; want13 HIT; hits13 4
ver_xh 2
bx "cexport plain edit"; ok13 "x=8"; want13 MISS; want13 RECORD; hits13 3
published_unit "$CAS13X" "$F13X/h.pion"
bx "cexport plain again"; ok13 "x=8"; want13 HIT; hits13 4; clean13
ver_xg 2
bx "cexport generic edit"; ok13 "x=11"; want13 MISS; hits13 0
ver_xg 1
bx "cexport generic back"; ok13 "x=8"; want13 HIT; hits13 4
# A package without generic bodies never looks a generic set up.
F13N="$TMP_DIR/tcset_plain"
mkdir -p "$F13N"
printf 'pub fn one() -> Int { 1 }\n' > "$F13N/a.pion"
printf 'pub fn main(w : World) -> Unit { io_println(w, one().to_string()) }\n' > "$F13N/m.pion"
for R in 1 2; do
  env PION_CACHE_DIR="$CAS13" PION_CAS_TRACE=1 "$PIONC" build -o "$TMP_DIR/out13_plain_$R" "$F13N/a.pion" "$F13N/m.pion" > "$TMP_DIR/err13" 2>&1 || { cat "$TMP_DIR/err13" >&2; fail "plain build $R failed"; }
  if grep -q '^\[cas\] tcset=' "$TMP_DIR/err13"; then cat "$TMP_DIR/err13" >&2; fail "plain package looked a tcset up"; fi
done
echo "  generic: cold RECORD -> HIT; plain-file edit HIT (1 unit re-emitted); signature edit MISS; generic fn/impl/method edit re-emits units, output == cold; G1->G2->G1 reuse; all-hit damaged/lost record MISS -> check -> RECORD -> HIT; forced full MISS; C-export + generic; non-generic package no lookup (OK)"

echo "=== fsum/hstat/osha [14/14]: typed PIR .peff sidecar, leaf-only body edit cold==warm, tamper recovery ==="
CAS14="$TMP_DIR/cas14"
F14="$TMP_DIR/peff_pkg"
mkdir -p "$F14" "$TMP_DIR/out14_1" "$TMP_DIR/out14_2" "$TMP_DIR/out14_3" "$TMP_DIR/out14_4" "$TMP_DIR/out14_cold2" "$TMP_DIR/out14_cold3"
cat > "$F14/c.pion" <<'PION'
pub fn leaf_val(xs : Array[String], x : Int) -> Int {
  x * 2 + xs.length()
}
PION
cat > "$F14/b.pion" <<'PION'
pub fn mid_step(xs : Array[String], n : Int) -> Int {
  leaf_val(xs, n) + 1
}
PION
# `s` stays live across the sibling call: borrowing it without RC is only sound
# while the transitive callee chain (a -> b -> c) never mutates `xs`.
cat > "$F14/a.pion" <<'PION'
pub fn sum_lens(xs : Array[String]) -> Int {
  let mut acc = 0
  let mut i = 0
  while i < xs.length() {
    let s = xs[i]
    let k = mid_step(xs, i)
    acc = acc + k + s.length()
    i = i + 1
  }
  acc
}
pub fn main(w : World) -> Unit {
  let xs = ["alpha_" + 1234567890.to_string(), "beta_" + 1234567890.to_string()]
  io_println(w, "peff=" + sum_lens(xs).to_string())
}
PION
env PION_CACHE_DIR="$CAS14" "$PIONC" build --release -o "$TMP_DIR/out14_1/app.bin" \
  "$F14/a.pion" "$F14/b.pion" "$F14/c.pion" || fail "peff cold failed"
[ "$("$TMP_DIR/out14_1/app.bin")" = "peff=39" ] || fail "peff cold wrong output: $("$TMP_DIR/out14_1/app.bin")"
unit_recs_open "$CAS14"
n_peff14=$(ls "$CAS14.recs"/*.peff 2>/dev/null | wc -l | tr -d ' ')
[ "$n_peff14" -eq 3 ] || fail "want 3 .peff sidecars, got $n_peff14"
# Verified sidecars alone supply the unit key on a hit. Evict the objects
# only, so selective emission must reconstruct the same sibling effects.
# peff_build [VAR=val...]: warm rebuild, the assignments in the environment of
# "$PIONC" only (a prefix on the function call would outlive it in POSIX sh).
peff_build() {
  env PION_CACHE_DIR="$CAS14" PION_CAS_TRACE=1 "$@" "$PIONC" build --release -o "$TMP_DIR/out14_2/app.bin" \
    "$F14/a.pion" "$F14/b.pion" "$F14/c.pion" 2>"$TMP_DIR/peff.trace" ||
    { cat "$TMP_DIR/peff.trace" >&2; fail "peff warm build failed"; }
  same_linked_image "$TMP_DIR/out14_2/app.bin" "$TMP_DIR/out14_1/app.bin" || fail "peff warm != cold"
}
rm -f "$CAS14"/obj/*.osha
peff_build
grep -q '^\[cas\] bin=[^ ]* HIT ' "$TMP_DIR/peff.trace" || fail "peff no-op missed bin"
for obj in "$CAS14"/obj/*.o; do
  [ "$(cut -f2 "${obj%.o}.osha")" = "$(sha256_of "$obj")" ] || fail "no-op did not republish verified .osha"
done
rm -f "$CAS14"/obj/*.o
peff_build
# Missing and corrupt peers in the same batch must both be repaired.
unit_recs_open "$CAS14"
p0=$(grep -l '^file 0:' "$CAS14.recs"/*.peff)
p2=$(grep -l '^file 2:' "$CAS14.recs"/*.peff)
cp "$p0" "$TMP_DIR/p0.ok"
cp "$p2" "$TMP_DIR/p2.ok"
rm -f "$p0"
printf 'broken\n' > "$p2"
unit_recs_close "$CAS14"
peff_build
unit_recs_open "$CAS14"
cmp "$p0" "$TMP_DIR/p0.ok" && cmp "$p2" "$TMP_DIR/p2.ok" || fail "peff batch repair"
echo "  .peff no-op, object eviction, missing + corrupt peers repaired (OK)"
# Edit ONLY the leaf c.pion body so it overwrites xs[0]: a.pion and b.pion are
# unchanged, but the transitive effect a -> b -> c now kills the borrow of `s`.
cat > "$F14/c.pion" <<'PION'
pub fn leaf_val(xs : Array[String], x : Int) -> Int {
  if xs.length() > 0 { xs[0] = "mutated_" + x.to_string() }
  x * 2 + xs.length()
}
PION
env PION_CACHE_DIR="$CAS14" "$PIONC" build --release -o "$TMP_DIR/out14_2/app.bin" \
  "$F14/a.pion" "$F14/b.pion" "$F14/c.pion" || fail "peff leaf-body edit failed"
env PION_CACHE_DIR="$TMP_DIR/cas14_cold2" "$PIONC" build --release -o "$TMP_DIR/out14_cold2/app.bin" \
  "$F14/a.pion" "$F14/b.pion" "$F14/c.pion" || fail "peff cold2 failed"
[ "$("$TMP_DIR/out14_2/app.bin")" = "peff=39" ] || fail "peff leaf-body edit wrong output: $("$TMP_DIR/out14_2/app.bin")"
same_linked_image "$TMP_DIR/out14_2/app.bin" "$TMP_DIR/out14_cold2/app.bin" || fail "peff leaf-body edit warm != cold"
# Damaged .peff sidecars (foreign header, zero checksum) are never trusted: rebuild matches cold.
unit_recs_open "$CAS14"
for pf in "$CAS14.recs"/*.peff; do
  printf 'peff3\nfp bad\npkg bad\nfile 0:bad\nsrc bad\nenv bad\nn 1\n#feff mid_step||||\nsha %s\n' "$(printf '0%.0s' $(seq 64))" > "$pf"
done
unit_recs_close "$CAS14"
env PION_CACHE_DIR="$CAS14" "$PIONC" build --release -o "$TMP_DIR/out14_3/app.bin" \
  "$F14/a.pion" "$F14/b.pion" "$F14/c.pion" || fail "peff tampered recovery failed"
same_linked_image "$TMP_DIR/out14_3/app.bin" "$TMP_DIR/out14_cold2/app.bin" || fail "peff tampered warm != cold"
# Leaf back to a pure body: warm must again match cold.
cat > "$F14/c.pion" <<'PION'
pub fn leaf_val(xs : Array[String], x : Int) -> Int {
  x * 3 + xs.length()
}
PION
env PION_CACHE_DIR="$CAS14" "$PIONC" build --release -o "$TMP_DIR/out14_4/app.bin" \
  "$F14/a.pion" "$F14/b.pion" "$F14/c.pion" || fail "peff pure edit failed"
env PION_CACHE_DIR="$TMP_DIR/cas14_cold3" "$PIONC" build --release -o "$TMP_DIR/out14_cold3/app.bin" \
  "$F14/a.pion" "$F14/b.pion" "$F14/c.pion" || fail "peff cold3 failed"
[ "$("$TMP_DIR/out14_4/app.bin")" = "peff=40" ] || fail "peff pure edit wrong output: $("$TMP_DIR/out14_4/app.bin")"
same_linked_image "$TMP_DIR/out14_4/app.bin" "$TMP_DIR/out14_cold3/app.bin" || fail "peff pure edit warm != cold"
echo "  .peff sidecars recorded, leaf-only body edit & damaged sidecar recovery cold==warm (OK)"

# Rows made again one file at a time equal the cold build's, and an edit that
# ends a summary (`make` returned a new array) reaches the file resting on it.
F14V="$TMP_DIR/peff_summary"
CAS14V="$TMP_DIR/cas14_summary"
mkdir -p "$F14V"
summary_make() {
  printf 'pub struct S { x : Int }\npub let KEPT : Array[Int] = [7]\npub fn noop(xs : Array[Int]) -> Unit { }\npub fn S::make(out : Int) -> Array[Int] {\n  let out : Array[Int] = %s\n  out.push(1)\n  out\n}\n' "$1" > "$F14V/a.pion"
}
cat > "$F14V/b.pion" <<'PION'
#verify
fn touch(mut a : Array[Int], b : Array[Int]) -> Unit { a[0] = b[0] }
pub fn main(w : World) -> Unit {
  let mut a = S::make(3)
  noop(a)
  let k : Array[Int] = KEPT
  touch(mut a, k)
  io_println(w, a[0].to_string())
}
PION
summary_build() {
  env PION_CACHE_DIR="$1" "$PIONC" build --release -o "$TMP_DIR/out14_v" "$F14V/a.pion" "$F14V/b.pion" >"$TMP_DIR/summary.log" 2>&1
}
summary_make '[]'
summary_build "$CAS14V" || { cat "$TMP_DIR/summary.log" >&2; fail "summary cold failed"; }
unit_recs_open "$CAS14V"
pa=$(grep -l '^file 0:' "$CAS14V.recs"/*.peff)
cp "$pa" "$TMP_DIR/pa.ok"
rm -f "$pa" "$CAS14V"/obj/*.o
unit_recs_close "$CAS14V"
summary_build "$CAS14V" || { cat "$TMP_DIR/summary.log" >&2; fail "summary warm failed"; }
unit_recs_open "$CAS14V"
cmp "$pa" "$TMP_DIR/pa.ok" || fail "summary rows warm != cold"
summary_make 'KEPT'
if summary_build "$CAS14V"; then fail "a stale summary kept b.pion unchecked"; fi
grep -q E_VERIFY_ALIASING "$TMP_DIR/summary.log" || { cat "$TMP_DIR/summary.log" >&2; fail "summary edit: wrong error"; }
# The same for a type that is not `Copy` though it holds no storage (`Float` in
# a container): the incremental build says what a cold one says.
summary_opt() {
  printf 'pub let KEPT : Array[Int] = [7]\npub fn opt(k : Option[Float]) -> Option[Float] { %s }\n' "$1" > "$F14V/a.pion"
}
cat > "$F14V/b.pion" <<'PION'
struct Box { o : Option[Float]; mut xs : Array[Int] }
#verify
fn touch(mut a : Array[Int], b : Array[Int]) -> Unit { a[0] = b[0] }
fn mk(k : Option[Float]) -> Box { Box::{ o: opt(k), xs: [1] } }
pub fn main(w : World) -> Unit {
  let mut s = mk(None)
  let k : Array[Int] = KEPT
  touch(mut s.xs, k)
  io_println(w, s.xs[0].to_string())
}
PION
summary_opt 'Some(1.0f)'
summary_build "$CAS14V" || { cat "$TMP_DIR/summary.log" >&2; fail "Option[Float] summary cold failed"; }
summary_opt 'let v : Option[Float] = Some(1.0f); let v = v; v'
if summary_build "$CAS14V"; then fail "a stale Option[Float] summary kept b.pion unchecked"; fi
grep -o '"code":"[A-Z_]*"' "$TMP_DIR/summary.log" > "$TMP_DIR/summary.warm" || true
if summary_build "$TMP_DIR/cas14_summary_cold"; then fail "Option[Float] summary: a cold build accepts the edit"; fi
grep -o '"code":"[A-Z_]*"' "$TMP_DIR/summary.log" | cmp - "$TMP_DIR/summary.warm" || fail "Option[Float] summary: warm and cold report different errors"
grep -q E_VERIFY_ALIASING "$TMP_DIR/summary.warm" || { cat "$TMP_DIR/summary.log" >&2; fail "Option[Float] summary: wrong error"; }
echo "  .peff summary rows cold==warm, an ended summary rechecks its reader (OK)"

# An edit inside a body whose result is a container or a tuple, or a new array,
# or which hands a parameter on to another function changes no signature: only
# the edited file gets a new object list (`.objs`, one per file whose inputs
# changed), none of the four others.
F14B="$TMP_DIR/body_only"
CAS14B="$TMP_DIR/cas14_body"
mkdir -p "$F14B"
body_a() {
  {
    printf 'fn label(n : Int) -> String { n.to_string() }\n'
    printf 'pub fn name_of(n : Int) -> Option[String] {\n  ignore(n * %s)\n  let r = label(n)\n  if n > 90 { return None }\n  Some(r)\n}\n' "$1"
    printf 'pub fn pair_of(n : Int) -> (Int, Float) {\n  ignore(n * %s)\n  let half = Float::from_int(n)\n  let r = (n, half)\n  r\n}\n' "$2"
    printf 'pub fn both_of(n : Int) -> Result[Int, String] {\n  ignore(n * %s)\n  let r = label(n)\n  if n > 0 { return Ok(n) }\n  Err(r)\n}\n' "$3"
    printf 'pub fn list_of(n : Int) -> Array[Int] {\n  ignore(n * %s)\n  let r : Array[Int] = []\n  r.push(n)\n  r\n}\n' "$4"
    printf 'fn put(xs : Array[Int], n : Int) -> Unit { xs.push(n) }\n'
    printf 'pub fn add_to(xs : Array[Int], n : Int) -> Unit {\n  ignore(n * %s)\n  put(xs, n)\n}\n' "$5"
  } > "$F14B/a.pion"
}
for f14 in b c d; do
  printf 'pub fn %s_len(n : Int) -> Int { n * 2 + 1 }\n' "$f14" > "$F14B/$f14.pion"
done
cat > "$F14B/main.pion" <<'PION'
pub fn main(w : World) -> Unit {
  let (n, _) = pair_of(b_len(1) + c_len(1) + d_len(1))
  let name = match name_of(n) { Some(s) => s; None => "-" }
  let ok = match both_of(n) { Ok(v) => v; Err(_) => 0 }
  let list = list_of(n)
  add_to(list, n)
  io_println(w, name + "," + ok.to_string() + "," + list.length().to_string())
}
PION
body_build() {
  env PION_CACHE_DIR="$1" "$PIONC" build --release -o "$2" "$F14B/a.pion" "$F14B/b.pion" "$F14B/c.pion" "$F14B/d.pion" "$F14B/main.pion" \
    >"$TMP_DIR/body.log" 2>&1 || { cat "$TMP_DIR/body.log" >&2; fail "body edit build failed"; }
  [ "$("$2")" = "9,9,2" ] || fail "body edit: wrong output"
}
body_lists() { unit_recs_open "$CAS14B"; find "$CAS14B.recs" -type f -name '*.objs' | wc -l | tr -d ' '; }
body_a 2 2 2 2 2
body_build "$CAS14B" "$TMP_DIR/body_warm"
lists14=$(body_lists)
[ "$lists14" = 5 ] || fail "body edit: $lists14 object lists of a cold build, want 5"
for step14 in 'Option result' 'tuple result' 'Result result' 'new array result' 'parameter handed on'; do
  case "$step14" in
    Option*) body_a 3 2 2 2 2 ;;
    tuple*) body_a 3 3 2 2 2 ;;
    Result*) body_a 3 3 3 2 2 ;;
    new*) body_a 3 3 3 3 2 ;;
    *) body_a 3 3 3 3 3 ;;
  esac
  body_build "$CAS14B" "$TMP_DIR/body_warm"
  now14=$(body_lists)
  [ $((now14 - lists14)) = 1 ] || fail "body edit ($step14): $((now14 - lists14)) files processed again, want 1"
  lists14=$now14
done
body_build "$TMP_DIR/cas14_body_cold" "$TMP_DIR/body_cold"
same_linked_image "$TMP_DIR/body_warm" "$TMP_DIR/body_cold" || fail "body edit warm != cold"
echo "  body edits of functions returning a container, a tuple or a new array, or handing a parameter on: one file each (OK)"

# A question no file asked before checks every file once and records all answers:
# the next edit checks one file, and so does the next one for which another
# unchanged file must also be compiled again.
F14Q="$TMP_DIR/new_question"
CAS14Q="$TMP_DIR/cas14_question"
mkdir -p "$F14Q"
printf 'pub let KEPT : Array[Int] = [7]\npub fn see(a : Array[Int], b : Array[Int]) -> Int { a.length() + b.length() }\n' > "$F14Q/a.pion"
printf 'pub fn far(a : Array[Int]) -> Int { see(a, KEPT) + 1 }\n' > "$F14Q/b.pion"
printf '#verify\npub fn touch(mut a : Array[Int], b : Array[Int]) -> Unit { a[0] = b[0] }\n' > "$F14Q/c.pion"
question_main() {
  printf 'pub fn main(w : World) -> Unit {\n  let mut a : Array[Int] = [%s]\n  ignore(%s)\n  touch(mut a, KEPT)\n  io_println(w, a[0].to_string())\n}\n' "$1" "$2" > "$F14Q/main.pion"
}
question_build() {
  env PION_CACHE_DIR="$CAS14Q" "$PIONC" build --release -o "$TMP_DIR/question" "$F14Q/a.pion" "$F14Q/b.pion" "$F14Q/c.pion" "$F14Q/main.pion" \
    >"$TMP_DIR/question.log" 2>&1 || { cat "$TMP_DIR/question.log" >&2; fail "new question ($1): build failed"; }
  [ "$("$TMP_DIR/question")" = 7 ] || fail "new question ($1): wrong output"
}
question_rows() { unit_recs_open "$CAS14Q" && cksum "$CAS14Q.recs"/*.peff | sort > "$1"; }
question_step() {
  question_rows "$TMP_DIR/rows.before"
  question_build "$1"
  question_rows "$TMP_DIR/rows.after"
  written=$(comm -13 "$TMP_DIR/rows.before" "$TMP_DIR/rows.after" | wc -l | tr -d ' ')
  [ "$written" = "$2" ] || fail "new question ($1): answers of $written files recorded, want $2"
}
question_main 1 'see(KEPT, KEPT)'
question_build cold
question_main 1 'far(a)'
question_step "asks for the first time" 3
question_main 2 'far(a)'
question_step "second edit" 1
question_main 3 'far(a)'
rm -f "$CAS14Q"/obj/*.o
question_step "third edit, no objects" 1
question_main 4 'far(a)'
question_step "fourth edit" 1
question_main 1 'far(a)'
question_step "back to a known version" 0
echo "  a new question about a body checks all files once, the next edits one (OK)"

# A "no" that rests on a "yes" found in another file: each edit of the file that
# asks, and of the file that says no, checks that one file (a count, so that
# every platform sees a check of the whole package at each edit).
F14N="$TMP_DIR/no_reads_yes"
CAS14N="$TMP_DIR/cas14_no_reads_yes"
mkdir -p "$F14N"
printf 'pub let KEPT : Array[Int] = [7]\npub fn leaf(n : Int) -> Array[Int] { [n] }\n' > "$F14N/a.pion"
printf '#verify\npub fn touch(mut a : Array[Int], b : Array[Int]) -> Unit { a[0] = b[0] }\n' > "$F14N/c.pion"
no_files() { # version of the function that says no, version of the caller
  printf 'pub fn pick(n : Int) -> Array[Int] { if n > %s { leaf(n) } else { KEPT } }\n' "$1" > "$F14N/b.pion"
  printf 'pub fn main(w : World) -> Unit {\n  let a = pick(9)\n  let mut c : Array[Int] = [%s]\n  touch(mut c, a)\n  io_println(w, c[0].to_string())\n}\n' "$2" > "$F14N/main.pion"
}
no_step() { # step, versions, files checked
  no_files "$2" "$3"
  env PION_CACHE_DIR="$CAS14N" PION_CAS_TRACE=1 "$PIONC" build --release -o "$TMP_DIR/no_reads_yes.bin" "$F14N/a.pion" "$F14N/b.pion" "$F14N/c.pion" "$F14N/main.pion" \
    >"$TMP_DIR/no.log" 2>&1 || { cat "$TMP_DIR/no.log" >&2; fail "no rests on yes ($1): build failed"; }
  [ "$("$TMP_DIR/no_reads_yes.bin")" = 9 ] || fail "no rests on yes ($1): wrong output"
  checked=$(sed -n 's|^\[cas\] checked=[^ ]* files=||p' "$TMP_DIR/no.log" | tr '\n' ' ')
  [ "$checked" = "$4" ] || { cat "$TMP_DIR/no.log" >&2; fail "no rests on yes ($1): checked '$checked', want '$4'"; }
}
no_step cold 1 1 "4/4 "
no_step "caller, first edit" 1 2 "1/4 "
no_step "caller, second edit" 1 3 "1/4 "
no_step "no, first edit" 2 3 "1/4 "
no_step "no, second edit" 3 3 "1/4 "
no_step "caller again" 3 4 "1/4 "
no_step "nothing" 3 4 ""
echo "  a no that rests on a yes in another file: each edit checks one file (OK)"

# Two files that call each other, each recorded as returning a new value beside
# another version of the other: put together they must not prove each other.
F14C="$TMP_DIR/circle"
CAS14C="$TMP_DIR/cas14_circle"
mkdir -p "$F14C"
printf '#verify\nfn touch(mut a : Bytes, b : Bytes) -> Unit { a[0] = b[0] }\n' > "$F14C/head.pion"
printf 'fn app(mut x : Bytes) -> Unit { touch(mut x, fx(3)) }\nfn app2(mut x : Bytes) -> Unit { touch(mut x, gy(3)) }\npub fn main(w : World) -> Unit { let mut b = Bytes::new(1); app(mut b); io_println(w, b.length().to_string()) }\n' > "$F14C/a_main.pion"
circle_file() { # file, function, function called, version
  if [ "$4" = 0 ]; then tail14="ignore($3(n - 1)); Bytes::new(1)"; else tail14="ignore(n); $3(n - 1)"; fi
  printf 'fn %s(n : Int) -> Bytes { if n == 0 { Bytes::new(1) } else { %s } }\n' "$2" "$tail14" > "$F14C/$1.pion"
}
circle_build() { # cache, version of x, version of y
  circle_file x fx gy "$2"
  circle_file y gy fx "$3"
  env PION_CACHE_DIR="$1" "$PIONC" build --release -o "$TMP_DIR/circle.bin" "$F14C/a_main.pion" "$F14C/head.pion" "$F14C/x.pion" "$F14C/y.pion" >"$TMP_DIR/circle.log" 2>&1
}
circle_build "$CAS14C" 1 0 || { cat "$TMP_DIR/circle.log" >&2; fail "circle: x1 + y0"; }
circle_build "$CAS14C" 0 1 || { cat "$TMP_DIR/circle.log" >&2; fail "circle: x0 + y1"; }
if circle_build "$CAS14C" 1 1; then fail "circle: two files prove each other"; fi
grep -o '"code":"[A-Z_]*"' "$TMP_DIR/circle.log" > "$TMP_DIR/circle.warm" || true
if circle_build "$TMP_DIR/cas14_circle_cold" 1 1; then fail "circle: a cold build accepts it"; fi
grep -o '"code":"[A-Z_]*"' "$TMP_DIR/circle.log" | cmp - "$TMP_DIR/circle.warm" || fail "circle: warm and cold report different errors"
[ "$(grep -c E_VERIFY_ALIASING "$TMP_DIR/circle.warm")" = 2 ] || { cat "$TMP_DIR/circle.log" >&2; fail "circle: want two errors"; }
circle_build "$CAS14C" 1 0 || { cat "$TMP_DIR/circle.log" >&2; fail "circle: back to x1 + y0"; }
echo "  files recorded beside different versions do not prove each other (OK)"

# Rows of an older format, with an unknown field or without the answers: never
# taken, made again as a cold build makes them, and an edit is still noticed.
summary_make '[]'
cat > "$F14V/b.pion" <<'PION'
#verify
fn touch(mut a : Array[Int], b : Array[Int]) -> Unit { a[0] = b[0] }
pub fn main(w : World) -> Unit {
  let mut a = S::make(3)
  noop(a)
  let k : Array[Int] = KEPT
  touch(mut a, k)
  io_println(w, a[0].to_string())
}
PION
CAS14R="$TMP_DIR/cas14_rows"
summary_build "$CAS14R" || { cat "$TMP_DIR/summary.log" >&2; fail "rows: cold failed"; }
rm -rf "$TMP_DIR/rows.ok" && mkdir "$TMP_DIR/rows.ok" && unit_recs_open "$CAS14R" && cp "$CAS14R.recs"/*.peff "$TMP_DIR/rows.ok/"
grep -q '^#fact S::make|r=2|' "$TMP_DIR"/rows.ok/*.peff || fail "rows: no answer recorded"
for how14 in header field deps gone; do
  summary_make '[]'
  unit_recs_open "$CAS14R"
  python3 -S - "$how14" "$CAS14R.recs"/*.peff <<'PY'
import hashlib, sys
for path in sys.argv[2:]:
    lines = open(path).read().split("\n")[:-2]
    how, rows = sys.argv[1], lines[7:]
    if how == "header": lines[0] = "peff2"
    if how == "field": rows = [r.replace("|p=", "|z=") if r.startswith("#fact ") else r for r in rows]
    if how == "deps": rows = [r + "other:r" if r.startswith("#fact ") else r for r in rows]
    if how == "gone": rows = [r for r in rows if not r.startswith("#fact ")]
    body = "\n".join(lines[:6] + ["n %d" % len(rows)] + rows) + "\n"
    open(path, "w").write(body + "sha " + hashlib.sha256(body.encode()).hexdigest() + "\n")
PY
  unit_recs_close "$CAS14R"
  rm -f "$CAS14R"/obj/*.o
  rm -rf "$TMP_DIR/cas14_rows_edit" && cp -R "$CAS14R" "$TMP_DIR/cas14_rows_edit"
  summary_build "$CAS14R" || { cat "$TMP_DIR/summary.log" >&2; fail "rows ($how14): build failed"; }
  unit_recs_open "$CAS14R"
  for f14 in "$TMP_DIR"/rows.ok/*.peff; do
    cmp "$f14" "$CAS14R.recs/${f14##*/}" || fail "rows ($how14): not made again as a cold build makes them"
  done
  summary_make 'KEPT'
  if summary_build "$TMP_DIR/cas14_rows_edit"; then fail "rows ($how14): an edit went unnoticed"; fi
  grep -q E_VERIFY_ALIASING "$TMP_DIR/summary.log" || { cat "$TMP_DIR/summary.log" >&2; fail "rows ($how14): wrong error"; }
done
echo "  answers of an older format, unknown or missing are made again (OK)"

# A generic body and a transitive sibling effect both contribute to the caller
# object. Change one input at a time and restore both in reverse order.
F14M="$TMP_DIR/generic_peff"
mkdir -p "$F14M"
cp "$F14/b.pion" "$F14M/b.pion"
cat > "$F14M/a.pion" <<'PION'
pub fn observe(xs : Array[String]) -> Int {
  let s = xs[0]
  let k = mid_step(xs, 0)
  s.length() + k + xs[0].length()
}
pub fn main(w : World) -> Unit {
  let xs = ["alpha_" + 1234567890.to_string()]
  io_println(w, "mix=" + adjust(observe(xs), "tag").to_string())
}
PION
mixed_generic() {
  printf 'pub fn adjust[T](n : Int, tag : T) -> Int { n + %s }\n' "$1" > "$F14M/g.pion"
}
mixed_leaf() {
  printf 'pub fn leaf_val(xs : Array[String], x : Int) -> Int {\n  %s\n  x * 2 + xs.length()\n}\n' "$1" > "$F14M/c.pion"
}
mixed_check() {
  stage14="$1"
  expect14="mix=$2"
  for cache14 in warm "cold_$stage14"; do
    dir14="$TMP_DIR/mix_$cache14"
    mkdir -p "$dir14"
    env PION_CACHE_DIR="$dir14/cas" "$PIONC" build --release -o "$dir14/app.bin" \
      "$F14M/a.pion" "$F14M/b.pion" "$F14M/c.pion" "$F14M/g.pion" || fail "mixed $stage14 $cache14 build"
    got14=$("$dir14/app.bin") || fail "mixed $stage14 $cache14 run"
    [ "$got14" = "$expect14" ] || fail "mixed $stage14 $cache14: got $got14, want $expect14"
  done
  same_linked_image "$TMP_DIR/mix_warm/app.bin" "$TMP_DIR/mix_cold_$stage14/app.bin" || fail "mixed $stage14 warm != cold"
}
# Original length 16, mid_step returns 2, and the replacement has length 9.
mixed_generic 1
mixed_leaf ''
mixed_check initial 35
mixed_generic 2
mixed_check generic 36
mixed_leaf 'xs[0] = "mutated_" + x.to_string()'
mixed_check effect 29
mixed_leaf ''
mixed_check effect_back 36
mixed_generic 1
mixed_check generic_back 35
echo "  generic body and transitive effect edits and reverts cold==warm (OK)"
}

e2e_pair summary_cases checked_input_cases
echo "[PASS] fsum_stat_cache"
