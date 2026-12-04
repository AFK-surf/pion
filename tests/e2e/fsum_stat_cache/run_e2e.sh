#!/bin/sh
# Incremental no-op / body-edit caches of the multi-file unit build path:
#   fsum   the package signature summary (`summarize_file_sigs`: sigs_hash,
#          const units, constant-initialization plan, function effects) is a
#          CAS entry `fsum:<key>` (`usig/<key>.fsum`), keyed by the compiler
#          fingerprint, the package name and the sha256 of every unit
#          signature text (`usig/<base>.sigh`);
#   hstat  source hashes are reused while a file's stat fingerprint (dev, ino,
#          size, mtime_ns, ctime_ns) is unchanged (`hstat/<paths>.tsv`);
#   osha   a CAS object's sha256 for the link-level early cutoff key is
#          recorded beside it (`obj/<key>.osha`, same fingerprint rule).
# Every incremental binary must equal a cold build of the same sources, byte
# for byte; PION_SIG_VERIFY_DEMAND=1 recomputes the summary on a hit and fails
# on any difference. PION_TEST_STAT_RACY_MS=0 turns the "changed within the
# timestamp granularity" check off so fresh files are cached at once (no sleep).
set -eu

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
# On Darwin, `ld` linker-signs a MISS while a CAS bin HIT re-signs via
# `codesign --force --sign -`, changing `LC_CODE_SIGNATURE`/`__LINKEDIT`
# padding while leaving `LC_UUID` and every code/data segment byte-identical.
same_as_cold() {
  inc="$BIN"
  build "$TMP_DIR/cold$N" || fail "$1: cold build failed"
  if [ "$(uname -s)" = "Darwin" ]; then
    python3 - "$inc" "$BIN" <<'PY' || fail "$1: incremental binary differs from a cold build"
import struct, sys

def macho_sig(path):
    data = open(path, "rb").read()
    magic, _, _, _, ncmds, sizeofcmds, _, _ = struct.unpack_from("<IIIIIIII", data, 0)
    if magic != 0xFEEDFACF:
        sys.exit(2)
    hdr_end = 32 + sizeofcmds
    off = 32
    uuid = None
    segs = []
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<II", data, off)
        if cmd == 0x1B:  # LC_UUID
            uuid = data[off + 8 : off + 24]
        elif cmd == 0x19:  # LC_SEGMENT_64
            name = data[off + 8 : off + 24].split(b"\0", 1)[0]
            fileoff, filesize = struct.unpack_from("<QQ", data, off + 40)
            if name != b"__LINKEDIT":
                start = max(fileoff, hdr_end) if fileoff < hdr_end else fileoff
                segs.append((name, data[start : fileoff + filesize]))
        off += cmdsize
    if uuid is None or not segs:
        sys.exit(2)
    return (uuid, segs)

sys.exit(0 if macho_sig(sys.argv[1]) == macho_sig(sys.argv[2]) else 1)
PY
  else
    cmp -s "$inc" "$BIN" || fail "$1: incremental binary differs from a cold build"
  fi
}

echo "=== fsum/hstat/osha [1/5]: cold, first incremental (MISS), no-op (HIT) ==="
build "$CAS" || fail "cold build failed"
expect_run "v-21:126" cold
build "$CAS" || fail "first incremental failed"
expect_fsum MISS "first incremental"
ls "$CAS"/usig/*.fsum > /dev/null 2>&1 || fail "no usig/*.fsum recorded"
[ "$(ls "$CAS"/usig/*.sigh | wc -l | tr -d ' ')" -eq 3 ] || fail "want one .sigh per unit"
for h in "$CAS"/usig/*.sigh; do
  want=$(sha256_of "${h%.sigh}.sig")
  [ "$(cat "$h")" = "$want" ] || fail "$(basename "$h") is not the sha256 of its .sig"
done
build "$CAS" || fail "no-op failed"
expect_fsum HIT no-op
expect_run "v-21:126" no-op
echo "  cold -> MISS (recorded) -> HIT (OK)"

echo "=== fsum/hstat/osha [2/5]: body edit keeps the summary, signature edit replaces it ==="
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

echo "=== fsum/hstat/osha [3/5]: damaged and tampered summaries ==="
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

echo "=== fsum/hstat/osha [4/5]: stat cache never serves a stale source hash ==="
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

echo "=== fsum/hstat/osha [5/5]: object hash sidecars ==="
n_osha=0
for o in "$CAS2"/obj/*.osha; do
  [ -e "$o" ] || continue
  obj="${o%.osha}.o"
  want=$(sha256_of "$obj")
  [ "$(cut -f2 "$o")" = "$want" ] || fail "$(basename "$o") does not hold its object's sha256"
  # A sidecar whose fingerprint no longer matches is ignored.
  printf 'x:1:2:3:4\t%s\n' "$(printf '0%.0s' $(seq 64))" > "$o"
  n_osha=$((n_osha + 1))
done
[ "$n_osha" -gt 0 ] || fail "no obj/*.osha recorded"
build "$CAS2" || fail "stale osha build failed"
expect_run "v-24:147" "stale osha"
same_as_cold "stale osha"
echo "  $n_osha sidecars hold their object's sha256; stale ones ignored (OK)"
echo "[PASS] fsum_stat_cache"
