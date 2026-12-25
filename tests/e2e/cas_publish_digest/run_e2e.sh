#!/bin/sh
# Object digests taken off the publisher's thread (`drv_obj_tmp_digest`) and
# reused for the link content key:
#   1. A cold parallel multi-unit build hashes each new `.o` on the QBE worker
#      that wrote it: every `obj/<key>.o` gets a record whose size and
#      SHA-256 are the file's own, and the link key built from those digests
#      equals the key a later build computes by hashing the objects afresh
#      (a warm rebuild outside the racy window hits the cached executable).
#   2. `--jobs 1` (serial publication) publishes the same objects under the
#      same link key.
#   3. A worker digest that cannot be taken (QBE left a truncated object) falls
#      back to the publisher's own measurement, which rejects the object: the
#      build fails, nothing half-published stays in `obj/`, and the next build
#      in that cache is correct.
#   4. Unpinnable `pins`: the private fallback still builds a correct program
#      and publishes no shared object.
#   5. A multi-package workspace: same `.cmeta` and link-key checks.
# Usage: sh tests/e2e/cas_publish_digest/run_e2e.sh <pionc>
set -eu
. "$(dirname -- "$0")/../lib.sh"

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  *) PIONC="$(CDPATH= cd -- "$(dirname -- "$PIONC")" && pwd)/$(basename -- "$PIONC")" ;;
esac

fail() {
  echo "FAIL (cas_publish_digest): $*" >&2
  exit 1
}

case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*) echo "cas_publish_digest: POSIX only, skipped"; exit 0 ;;
esac

TMP_DIR="$(mktemp -d)"
TMP_DIR="$(CDPATH= cd -- "$TMP_DIR" && pwd)"
trap 'chmod -R u+rwx "$TMP_DIR" 2>/dev/null || true; rm -rf "$TMP_DIR"' EXIT

# A plain source directory of 7 files (the unit pipeline: one unit per file,
# compiled by parallel QBE workers), and a 2-package workspace.
gen_unit() { # gen_unit <file> <tag>
  {
    i=0
    while [ "$i" -lt 60 ]; do
      printf 'pub fn %s_f%d(n : Int) -> String {\n  let s = "%s unit %d " + n.to_string()\n  if n > %d { s + "!" } else { s }\n}\n\n' "$1" "$i" "$1" "$i" "$i"
      i=$((i + 1))
    done
  } > "$2"
}
PKG="$TMP_DIR/pkg"
mkdir -p "$PKG"
for U in u1 u2 u3 u4 u5 u6; do
  gen_unit "$U" "$PKG/$U.pion"
done
cat > "$PKG/main.pion" <<'PION'
pub fn main(world : World) -> Int {
  io_println(world, u1_f3(7) + "|" + u2_f9(1) + "|" + u3_f59(60) + "|" + u4_f0(0) + "|" + u5_f30(31) + "|" + u6_f1(1))
  0
}
PION
EXPECTED="u1 unit 3 7!|u2 unit 9 1|u3 unit 59 60!|u4 unit 0 0|u5 unit 30 31!|u6 unit 1 1"

WS="$TMP_DIR/ws"
mkdir -p "$WS/liba/src" "$WS/app/src"
printf '[package]\nname = "liba"\nversion = "0.1.0"\n' > "$WS/liba/pion.toml"
gen_unit la "$WS/liba/src/la.pion"
gen_unit lb "$WS/liba/src/lb.pion"
printf '[package]\nname = "app"\nversion = "0.1.0"\n\n[dependencies]\nliba = { path = "../liba" }\n' > "$WS/app/pion.toml"
printf 'import "liba"\n\npub fn main(world : World) -> Int {\n  io_println(world, liba::la_f2(5) + "|" + liba::lb_f40(1))\n  0\n}\n' > "$WS/app/src/main.pion"
WS_EXPECTED="la unit 2 5!|lb unit 40 1"

# Every shared CAS object of a multi-file build is listed in the package's
# records with the size and SHA-256 of its own bytes.
check_recs() { # check_recs <cas> <label> <min objects>
  python3 - "$1" "$2" "$3" "$E2E_DIR" <<'PY' || fail "$2: an object list does not match its object"
import hashlib, os, sys
sys.path.insert(0, sys.argv[4])
sys.dont_write_bytecode = True
import unit_recs
cas, label, want = sys.argv[1], sys.argv[2], int(sys.argv[3])
names = os.listdir(os.path.join(cas, "obj"))
tmps = [f for f in names if ".tmp." in f]
assert not tmps, f"{label}: temporaries left in obj/: {tmps}"
listed = {}
for name, body in unit_recs.read(cas).items():
    if name.endswith(".objs"):
        head, rows = body.decode().split("\n", 1)
        tag, unit, mac = head.split("\t")
        assert (tag, unit) == ("objs-v2", name[:-5]), f"{label}: malformed {name}"
        assert mac == hashlib.sha256(f"objs-v2|{unit}|{rows}".encode()).hexdigest(), f"{label}: {name} checksum"
        for row in rows.splitlines():
            key, size, sha = row.split("\t")
            listed[key] = (int(size), sha)
objs = sorted(f[:-2] for f in names if f.endswith(".o"))
assert len(objs) >= want, f"{label}: only {len(objs)} objects (want >= {want})"
assert objs == sorted(listed), f"{label}: objects {objs}, listed {sorted(listed)}"
for key in objs:
    data = open(os.path.join(cas, "obj", key + ".o"), "rb").read()
    assert listed[key] == (len(data), hashlib.sha256(data).hexdigest()), f"{label}: {key}.o differs from its record"
print(f"{label}: {len(objs)} objects match their records")
PY
}
# Every shared object of a workspace build carries a `.cmeta` that matches its own bytes.
check_cmeta() { # check_cmeta <cas> <label> <min objects>
  python3 - "$1/obj" "$2" "$3" <<'PY' || fail "$2: .cmeta does not match its object"
import hashlib, os, sys
obj, label = sys.argv[1], sys.argv[2]
objs = sorted(f for f in os.listdir(obj) if f.endswith(".o"))
assert objs, f"{label}: no objects in {obj}"
tmps = [f for f in os.listdir(obj) if ".tmp." in f]
assert not tmps, f"{label}: temporaries left in obj/: {tmps}"
checked = 0
for f in objs:
    p = os.path.join(obj, f)
    cm = p[:-2] + ".cmeta"
    assert os.path.exists(cm), f"{label}: missing .cmeta for {f}"
    cols = open(cm).read().rstrip("\n").split("\t")
    assert len(cols) == 5 and cols[0] == "cmeta-v1" and cols[1] == f[:-2], f"{label}: malformed {cm}: {cols}"
    want_csum = hashlib.sha256(f"cmeta-v1|{cols[1]}|{cols[2]}|{cols[3]}".encode()).hexdigest()
    assert cols[4] == want_csum, f"{label}: {cm} checksum column does not match"
    data = open(p, "rb").read()
    assert int(cols[2]) == len(data), f"{label}: {f} size {len(data)} != .cmeta {cols[2]}"
    assert cols[3] == hashlib.sha256(data).hexdigest(), f"{label}: {f} sha256 != .cmeta"
    checked += 1
want = int(sys.argv[3])
assert checked >= want, f"{label}: only {checked} objects with .cmeta (want >= {want})"
print(f"{label}: {checked} objects match their .cmeta")
PY
}
bin_key() { # bin_key <trace> <HIT|MISS>
  sed -n "s/^\[cas\] bin=[^ ]* $2 key=\([0-9a-f]*\).*/\1/p" "$1" | tail -1
}

# 1. Cold parallel build, then a warm rebuild with the racy window off: the
# warm build hashes every object afresh and must land on the same executable.
CAS1="$TMP_DIR/cas1"
PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS1" "$PIONC" build --jobs 4 -o "$TMP_DIR/a1" "$PKG" 2>"$TMP_DIR/t1.err" ||
  { cat "$TMP_DIR/t1.err" >&2; fail "cold --jobs 4 build failed"; }
[ "$("$TMP_DIR/a1")" = "$EXPECTED" ] || fail "cold --jobs 4 output"
check_recs "$CAS1" "cold --jobs 4" 7
K1="$(bin_key "$TMP_DIR/t1.err" MISS)"
[ -n "$K1" ] || fail "no bin MISS key in the cold trace"
PION_TEST_STAT_RACY_MS=0 PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS1" "$PIONC" build --jobs 4 -o "$TMP_DIR/a1w" "$PKG" 2>"$TMP_DIR/t1w.err" ||
  fail "warm --jobs 4 build failed"
[ "$("$TMP_DIR/a1w")" = "$EXPECTED" ] || fail "warm --jobs 4 output"
K1W="$(bin_key "$TMP_DIR/t1w.err" HIT)"
[ "$K1W" = "$K1" ] || fail "warm rebuild did not hit the cold executable (cold key $K1, warm HIT '$K1W')"
echo "(1) cold --jobs 4: worker digests == records == fresh hashes (bin key $K1) -> OK"

# 2. Serial publication: same objects, same link key.
CAS2="$TMP_DIR/cas2"
PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS2" "$PIONC" build --jobs 1 -o "$TMP_DIR/a2" "$PKG" 2>"$TMP_DIR/t2.err" ||
  fail "cold --jobs 1 build failed"
[ "$("$TMP_DIR/a2")" = "$EXPECTED" ] || fail "cold --jobs 1 output"
check_recs "$CAS2" "cold --jobs 1" 7
K2="$(bin_key "$TMP_DIR/t2.err" MISS)"
[ "$K2" = "$K1" ] || fail "--jobs 1 bin key $K2 != --jobs 4 bin key $K1"
echo "(2) cold --jobs 1: same link key -> OK"

# 3. QBE leaves one truncated object: the worker's digest is empty, the
# publisher measures it itself and rejects it.
REAL_QBE="${PION_QBE:-}"
if [ -z "$REAL_QBE" ]; then
  REAL_QBE="$(cd "$PKG" && "$PIONC" doctor --json | python3 -S -c 'import json,sys; print(json.load(sys.stdin)["qbe"]["path"])')"
fi
[ -x "$REAL_QBE" ] || fail "no qbe found ($REAL_QBE)"
cat > "$TMP_DIR/qbe_trunc.sh" <<QBEWRAP
#!/bin/sh
"$REAL_QBE" "\$@"
_rc=\$?
# mkdir is atomic: only the first of the concurrent QBE batches truncates.
if [ "\$_rc" -eq 0 ] && mkdir "$TMP_DIR/trunc_fired" 2>/dev/null; then
  for _a in "\$@"; do
    case "\$_a" in
      *.o)
        if [ -f "\$_a" ]; then
          head -c 16 "\$_a" > "\$_a.cut" && mv "\$_a.cut" "\$_a"
          break
        fi
        ;;
    esac
  done
fi
exit \$_rc
QBEWRAP
chmod +x "$TMP_DIR/qbe_trunc.sh"
CAS3="$TMP_DIR/cas3"
if PION_QBE="$TMP_DIR/qbe_trunc.sh" PION_CACHE_DIR="$CAS3" "$PIONC" build --jobs 4 -o "$TMP_DIR/a3" "$PKG" 2>"$TMP_DIR/t3.err"; then
  fail "a truncated compiled object was published"
fi
[ -d "$TMP_DIR/trunc_fired" ] || fail "the truncating qbe wrapper never ran"
grep -q "truncated compiled object" "$TMP_DIR/t3.err" || { cat "$TMP_DIR/t3.err" >&2; fail "expected 'truncated compiled object'"; }
python3 - "$CAS3/obj" <<'PY' || fail "truncated publish left debris in obj/"
import os, sys
obj = sys.argv[1]
names = os.listdir(obj) if os.path.isdir(obj) else []
assert not [f for f in names if ".tmp." in f], names
assert not [f for f in names if f.endswith(".o") and os.path.getsize(os.path.join(obj, f)) < 64], names
PY
PION_QBE="$TMP_DIR/qbe_trunc.sh" PION_CACHE_DIR="$CAS3" "$PIONC" build --jobs 4 -o "$TMP_DIR/a3" "$PKG" ||
  fail "rebuild after the rejected object failed"
[ "$("$TMP_DIR/a3")" = "$EXPECTED" ] || fail "rebuild after the rejected object: output"
check_recs "$CAS3" "rebuild after a truncated object" 7
echo "(3) truncated object -> publisher fallback rejects it, cache stays clean, rebuild OK"

# 4. Unpinnable pins: private fallback, no shared object published.
CAS4="$TMP_DIR/cas4"
mkdir -p "$CAS4"
printf 'not-a-dir' > "$CAS4/pins"
PION_CACHE_DIR="$CAS4" "$PIONC" build --jobs 4 -o "$TMP_DIR/a4" "$PKG" 2>"$TMP_DIR/t4.err" ||
  { cat "$TMP_DIR/t4.err" >&2; fail "unpinnable build failed"; }
[ "$("$TMP_DIR/a4")" = "$EXPECTED" ] || fail "unpinnable build output"
python3 - "$CAS4/obj" <<'PY' || fail "unpinnable build published shared objects"
import os, sys
obj = sys.argv[1]
names = os.listdir(obj) if os.path.isdir(obj) else []
shared = [f for f in names if f.endswith(".o")]
assert not shared, f"published unpinned shared objects: {shared}"
assert not [f for f in names if ".tmp." in f], names
PY
echo "(4) unpinnable pins -> private objects only, correct program -> OK"

# 5. Workspace: `.cmeta` and link key through the package DAG.
CAS5="$TMP_DIR/cas5"
PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS5" "$PIONC" build --jobs 4 -o "$TMP_DIR/w1" "$WS/app" 2>"$TMP_DIR/t5.err" ||
  { cat "$TMP_DIR/t5.err" >&2; fail "cold workspace build failed"; }
[ "$("$TMP_DIR/w1")" = "$WS_EXPECTED" ] || fail "cold workspace output"
check_cmeta "$CAS5" "cold workspace" 2
K5="$(bin_key "$TMP_DIR/t5.err" MISS)"
[ -n "$K5" ] || fail "no bin MISS key in the workspace trace"
PION_TEST_STAT_RACY_MS=0 PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS5" "$PIONC" build --jobs 4 -o "$TMP_DIR/w1w" "$WS/app" 2>"$TMP_DIR/t5w.err" ||
  fail "warm workspace build failed"
K5W="$(bin_key "$TMP_DIR/t5w.err" HIT)"
[ "$K5W" = "$K5" ] || fail "warm workspace rebuild did not hit the cold executable (cold key $K5, warm HIT '$K5W')"
echo "(5) workspace: .cmeta + link key -> OK"
echo "cas_publish_digest: PASS"
