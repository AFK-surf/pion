#!/bin/sh
# P144 E2E: unit action cache + QBE chunk splitting on the multi-file (unit)
# build path.
#   1. A unit whose SSA reaches the chunk threshold is cut into several QBE
#      chunk objects listed by its `obj/<unit key>.objs` manifest; the binary
#      behaves exactly like the unsplit `--emit-ssa` build.
#   2. A warm rebuild reuses every chunk (no new objects).
#   3. Editing one function late OR early (with a new string literal & closure)
#      in the big unit recompiles only the chunks whose SSA changed, not the
#      whole unit.
#   4. A chunk object evicted behind the manifest's back, or a corrupt
#      manifest, is rebuilt instead of trusted.
#   5. A package without `main` keeps one object per unit.
set -eu

PIONC="${1:-}"
if [ -z "$PIONC" ]; then
  echo "usage: $0 <pionc>" >&2
  exit 1
fi
case "$PIONC" in
  /*) ;;
  *) PIONC="$(pwd)/$PIONC" ;;
esac

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"
OBJ="$PION_CACHE_DIR/obj"

echo "=== E2E: p144_unit_chunk_action_cache ==="

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

# A plain multi-file directory takes the unit path (one unit per file).
mkdir -p "$TMP_DIR/app"
cat > "$TMP_DIR/app/main.pion" <<'PION'
pub fn main(world : World) -> Int {
  io_println(world, "sum=" + gen_all(world_args(world).length()).to_string())
  0
}
PION
# gen.pion: 2400 functions (half private, with their own string data) so the
# unit's SSA is well past the 4 MiB chunk threshold.
gen() {
  python3 - "$1" "${2:-0}" <<'PY'
import sys
last = int(sys.argv[1])
early = int(sys.argv[2])
n = 2400
out = []
for k in range(n):
    vis = "pub " if k % 2 == 0 else ""
    c = last if k == n - 1 else k * 7 + 3
    extra = ""
    if k == 0 and early != 0:
        extra = f'  let f = fn(z : Int) -> Int {{ z + {early} }}; let _es = "early_edit_str_{early}"; acc = acc + f(_es.length())\n'
    out.append(f"""{vis}fn gen_{k}(x : Int) -> Int {{
  let s = "gen_{k}_" + x.to_string()
  let mut acc = x + {c}
{extra}  let mut i = 0
  while i < 6 {{
    acc = (acc * 31 + s.length() + i) % 1000003
    if acc % 7 == 3 {{
      acc = acc + "pad_{k}".length()
    }}
    i = i + 1
  }}
  acc
}}
""")
out.append("pub fn gen_all(x : Int) -> Int {\n  let mut t = 0\n")
for k in range(n):
    out.append(f"  t = (t + gen_{k}(x)) % 1000000007\n")
out.append("  t\n}\n")
sys.stdout.write("".join(out))
PY
}
gen 11 > "$TMP_DIR/app/gen.pion"

nobj() {
  ls -1 "$OBJ" | grep -c '\.o$' || true
}

# Unsplit reference: `--emit-ssa` compiles the package as one program.
ref_out() {
  "$PIONC" build --emit-ssa "$TMP_DIR/ref.ssa" -o "$TMP_DIR/ref" "$TMP_DIR/app" > /dev/null
  "$TMP_DIR/ref"
}

# 1. Cold build: the big unit is split, the binary matches the reference.
"$PIONC" build -o "$TMP_DIR/app1" "$TMP_DIR/app"
OUT1="$("$TMP_DIR/app1")"
REF1="$(PION_CACHE_DIR="$TMP_DIR/cas_ref" ref_out)"
[ "$OUT1" = "$REF1" ] || fail "split build output ($OUT1) != unsplit reference ($REF1)"
python3 - "$OBJ" <<'PY'
import os, sys
obj = sys.argv[1]
mans = [f for f in os.listdir(obj) if f.endswith(".objs")]
assert len(mans) == 2, f"expected 2 unit manifests, got {mans}"
counts = sorted(len(open(os.path.join(obj, m)).read().split()) for m in mans)
assert counts[0] == 1 and counts[1] >= 2, f"expected one split unit, chunk counts {counts}"
for m in mans:
    for k in open(os.path.join(obj, m)).read().split():
        assert os.path.isfile(os.path.join(obj, k + ".o")), f"manifest {m} lists missing {k}.o"
PY
N1="$(nobj)"
echo "cold: $OUT1, $N1 objects"

# 2. Warm rebuild: everything reused.
"$PIONC" build -o "$TMP_DIR/app2" "$TMP_DIR/app"
[ "$("$TMP_DIR/app2")" = "$OUT1" ] || fail "warm rebuild output changed"
[ "$(nobj)" = "$N1" ] || fail "warm rebuild created objects ($N1 -> $(nobj))"

# 3. Edit the last function: only the chunks whose SSA changed recompile.
CHUNKS="$(python3 - "$OBJ" <<'PY'
import os, sys
obj = sys.argv[1]
print(max(len(open(os.path.join(obj, m)).read().split()) for m in os.listdir(obj) if m.endswith(".objs")))
PY
)"
gen 12345 > "$TMP_DIR/app/gen.pion"
"$PIONC" build -o "$TMP_DIR/app3" "$TMP_DIR/app"
OUT3="$("$TMP_DIR/app3")"
REF3="$(PION_CACHE_DIR="$TMP_DIR/cas_ref" ref_out)"
[ "$OUT3" = "$REF3" ] || fail "edited split build output ($OUT3) != unsplit reference ($REF3)"
[ "$OUT3" != "$OUT1" ] || fail "edit did not change the output"
NEW3=$(( $(nobj) - N1 ))
echo "edit: $OUT3, $NEW3 new objects for a unit of $CHUNKS chunks"
[ "$NEW3" -ge 1 ] && [ "$NEW3" -lt "$CHUNKS" ] || fail "edit recompiled $NEW3 objects, expected 1..$((CHUNKS - 1))"

# 3b. Edit the very first function (gen_0) with a brand-new string literal and
#     closure: per-function %tN/label numbering + content-addressed literals +
#     per-fn closure symbols keep later chunks byte-identical (1..2 new objects,
#     never a full-unit recompile).
N3="$(nobj)"
gen 12345 77 > "$TMP_DIR/app/gen.pion"
"$PIONC" build -o "$TMP_DIR/app3b" "$TMP_DIR/app"
OUT3B="$("$TMP_DIR/app3b")"
REF3B="$(PION_CACHE_DIR="$TMP_DIR/cas_ref" ref_out)"
[ "$OUT3B" = "$REF3B" ] || fail "early-edited split build output ($OUT3B) != unsplit reference ($REF3B)"
[ "$OUT3B" != "$OUT3" ] || fail "early edit did not change the output"
NEW3B=$(( $(nobj) - N3 ))
echo "early edit: $OUT3B, $NEW3B new objects for a unit of $CHUNKS chunks"
[ "$NEW3B" -ge 1 ] && [ "$NEW3B" -lt "$CHUNKS" ] || fail "early edit recompiled $NEW3B objects, expected 1..$((CHUNKS - 1))"
OUT3="$OUT3B"

# 4a. A chunk object evicted behind the manifest's back is rebuilt.
VICTIM="$(python3 - "$OBJ" <<'PY'
import os, sys
obj = sys.argv[1]
# manifest of the split unit, written by the last build
mans = [m for m in os.listdir(obj) if m.endswith(".objs")]
mans.sort(key=lambda m: os.stat(os.path.join(obj, m)).st_mtime_ns)
for m in reversed(mans):
    keys = open(os.path.join(obj, m)).read().split()
    if len(keys) > 1:
        print(keys[-1])
        break
PY
)"
rm -f "$OBJ/$VICTIM.o"
"$PIONC" build -o "$TMP_DIR/app4" "$TMP_DIR/app"
[ "$("$TMP_DIR/app4")" = "$OUT3" ] || fail "rebuild after a lost chunk object changed the output"
[ -s "$OBJ/$VICTIM.o" ] || fail "lost chunk object $VICTIM.o was not rebuilt"

# 4b. A corrupt manifest is a miss, never trusted.
for m in "$OBJ"/*.objs; do
  printf 'not-a-key\n' > "$m"
done
"$PIONC" build -o "$TMP_DIR/app5" "$TMP_DIR/app"
[ "$("$TMP_DIR/app5")" = "$OUT3" ] || fail "rebuild after corrupt manifests changed the output"
python3 - "$OBJ" <<'PY'
import os, sys
obj = sys.argv[1]
# this build's two units rewrote theirs (stale ones from before the edit stay)
valid = [m for m in os.listdir(obj) if m.endswith(".objs") and
         all(len(k) == 64 for k in open(os.path.join(obj, m)).read().split())]
assert len(valid) == 2, f"expected the 2 current unit manifests rewritten, got {valid}"
PY

# 5. No `main`: one object per unit.
mkdir -p "$TMP_DIR/lib"
cp "$TMP_DIR/app/gen.pion" "$TMP_DIR/lib/gen.pion"
cat > "$TMP_DIR/lib/extra.pion" <<'PION'
pub fn lib_extra(x : Int) -> Int {
  gen_all(x) + 1
}
PION
LIB_CAS="$TMP_DIR/cas_lib"
PION_CACHE_DIR="$LIB_CAS" "$PIONC" build "$TMP_DIR/lib" > /dev/null
python3 - "$LIB_CAS/obj" <<'PY'
import os, sys
obj = sys.argv[1]
mans = [f for f in os.listdir(obj) if f.endswith(".objs")]
assert mans, "library build wrote no unit manifests"
for m in mans:
    keys = open(os.path.join(obj, m)).read().split()
    assert len(keys) == 1, f"library unit {m} was split: {keys}"
PY

echo "[PASS] E2E p144_unit_chunk_action_cache"
