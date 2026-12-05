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
[ "$NEW3B" -ge 1 ] && [ "$NEW3B" -le 2 ] || fail "early edit recompiled $NEW3B objects, expected 1..2"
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

# 6. Multi-package Native workspace: large package (>= 4 MiB SSA, 50% private +
#    50% pub functions) splits into chunk objects under `obj/<pkg_key>.objs`
#    while small packages stay single `obj/<pkg_key>.o`; deterministic across
#    `--jobs 1` vs `--jobs 4`; warm rebuilds reuse 100%; late & early edits
#    reuse unchanged chunks; evicted chunk & corrupt manifest rebuild cleanly;
#    `--emit-obj` stays single `.o` even sharing CAS; `pionc test` and
#    `--emit-staticlib` link all chunks cleanly; `cache prune` accounts for all.
WS_DIR="$TMP_DIR/ws"
mkdir -p "$WS_DIR/big_dep/src" "$WS_DIR/app/src"
cat > "$WS_DIR/pion.toml" <<'TOML'
[workspace]
members = ["big_dep", "app"]
TOML
cat > "$WS_DIR/big_dep/pion.toml" <<'TOML'
[package]
name = "big_dep"
version = "0.1.0"
TOML
cat > "$WS_DIR/app/pion.toml" <<'TOML'
[package]
name = "app"
version = "0.1.0"

[dependencies]
big_dep = { path = "../big_dep" }
TOML
cat > "$WS_DIR/app/src/main.pion" <<'PION'
import "big_dep"

pub fn main(world : World) -> Int {
  io_println(world, "ws_sum=" + big_dep::gen_all(world_args(world).length()).to_string())
  0
}

test "links split workspace dep" {
  if big_dep::gen_all(1) <= 0 {
    panic("expected positive gen_all")
  }
}
PION
gen 11 > "$WS_DIR/big_dep/src/lib.pion"

WS_CAS4="$TMP_DIR/cas_ws4"
WS_CAS1="$TMP_DIR/cas_ws1"
PION_CACHE_DIR="$WS_CAS4" "$PIONC" build --jobs 4 -o "$TMP_DIR/ws_app4" "$WS_DIR/app"
PION_CACHE_DIR="$WS_CAS1" "$PIONC" build --jobs 1 -o "$TMP_DIR/ws_app1" "$WS_DIR/app"
WS_OUT4="$("$TMP_DIR/ws_app4")"
WS_OUT1="$("$TMP_DIR/ws_app1")"
[ "$WS_OUT4" = "$WS_OUT1" ] || fail "ws --jobs 4 ($WS_OUT4) != --jobs 1 ($WS_OUT1)"
[ "$WS_OUT4" = "ws_$OUT1" ] || fail "ws output ($WS_OUT4) != reference (ws_$OUT1)"

WS_CHUNKS="$(python3 - "$WS_CAS4/obj" "$WS_CAS1/obj" <<'PY'
import os, sys
o4, o1 = sys.argv[1], sys.argv[2]
m4 = [f for f in os.listdir(o4) if f.endswith(".objs")]
m1 = [f for f in os.listdir(o1) if f.endswith(".objs")]
# Exactly 1 split package (`big_dep`); small `app` stays single `.o` without `.objs`.
assert len(m4) == 1 and m4 == m1, f"expected 1 matching .objs manifest, got j4={m4} j1={m1}"
k4 = open(os.path.join(o4, m4[0])).read().split()
k1 = open(os.path.join(o1, m1[0])).read().split()
assert len(k4) >= 2 and k4 == k1, f"chunk keys mismatch j4={k4} j1={k1}"
for k in k4:
    assert os.path.isfile(os.path.join(o4, k + ".o")), f"missing chunk {k}.o"
o4_all = sorted(f for f in os.listdir(o4) if f.endswith(".o"))
o1_all = sorted(f for f in os.listdir(o1) if f.endswith(".o"))
assert o4_all == o1_all and len(o4_all) == len(k4) + 1, f"expected {len(k4)+1} .o files, got {o4_all}"
print(len(k4))
PY
)"
WS_N1="$(ls -1 "$WS_CAS4/obj" | grep -c '\.o$' || true)"
echo "ws cold: $WS_OUT4, $WS_N1 objects ($WS_CHUNKS chunks in big_dep + 1 in app)"

# 6b. Warm workspace rebuild reuses every object.
PION_CACHE_DIR="$WS_CAS4" "$PIONC" build --jobs 4 -o "$TMP_DIR/ws_app4_warm" "$WS_DIR/app"
[ "$("$TMP_DIR/ws_app4_warm")" = "$WS_OUT4" ] || fail "ws warm rebuild output changed"
WS_N_WARM="$(ls -1 "$WS_CAS4/obj" | grep -c '\.o$' || true)"
[ "$WS_N_WARM" = "$WS_N1" ] || fail "ws warm rebuild created objects ($WS_N1 -> $WS_N_WARM)"

# 6c. Late private/pub edit in `big_dep`: only changed chunk(s) recompile (+ app if sig changed).
gen 12345 > "$WS_DIR/big_dep/src/lib.pion"
PION_CACHE_DIR="$WS_CAS4" "$PIONC" build --jobs 4 -o "$TMP_DIR/ws_app4_edit" "$WS_DIR/app"
WS_OUT_EDIT="$("$TMP_DIR/ws_app4_edit")"
[ "$WS_OUT_EDIT" != "$WS_OUT4" ] || fail "ws late edit did not change output"
WS_NEW_EDIT=$(( $(ls -1 "$WS_CAS4/obj" | grep -c '\.o$' || true) - WS_N1 ))
echo "ws late edit: $WS_OUT_EDIT, $WS_NEW_EDIT new objects for big_dep of $WS_CHUNKS chunks"
[ "$WS_NEW_EDIT" -ge 1 ] && [ "$WS_NEW_EDIT" -lt "$WS_CHUNKS" ] || fail "ws late edit recompiled $WS_NEW_EDIT objects, expected 1..$((WS_CHUNKS - 1))"

# 6d. Early edit in `big_dep` (new string literal + closure): <= 2 chunks of `big_dep` recompile
#     (note `app.o` also recompiles if `big_dep`'s `.pionstub` changed, so diff `big_dep`'s `.objs` directly).
WS_PREV_KEYS="$(python3 - "$WS_CAS4/obj" <<'PY'
import os, sys
obj = sys.argv[1]
mans = sorted((os.stat(os.path.join(obj, m)).st_mtime_ns, m) for m in os.listdir(obj) if m.endswith(".objs"))
print(" ".join(open(os.path.join(obj, mans[-1][1])).read().split()))
PY
)"
gen 12345 77 > "$WS_DIR/big_dep/src/lib.pion"
PION_CACHE_DIR="$WS_CAS4" "$PIONC" build --jobs 4 -o "$TMP_DIR/ws_app4_early" "$WS_DIR/app"
WS_OUT_EARLY="$("$TMP_DIR/ws_app4_early")"
[ "$WS_OUT_EARLY" != "$WS_OUT_EDIT" ] || fail "ws early edit did not change output"
WS_NEW_EARLY="$(python3 - "$WS_CAS4/obj" "$WS_PREV_KEYS" <<'PY'
import os, sys
obj = sys.argv[1]
prev = set(sys.argv[2].split())
mans = sorted((os.stat(os.path.join(obj, m)).st_mtime_ns, m) for m in os.listdir(obj) if m.endswith(".objs"))
cur = open(os.path.join(obj, mans[-1][1])).read().split()
changed = [k for k in cur if k not in prev]
print(len(changed))
PY
)"
echo "ws early edit: $WS_OUT_EARLY, $WS_NEW_EARLY new chunks in big_dep of $WS_CHUNKS chunks"
[ "$WS_NEW_EARLY" -ge 1 ] && [ "$WS_NEW_EARLY" -le 2 ] || fail "ws early edit recompiled $WS_NEW_EARLY chunks, expected 1..2"

# 6e. Evicted chunk `.o` behind `.objs` manifest is rebuilt cleanly.
WS_VICTIM="$(python3 - "$WS_CAS4/obj" <<'PY'
import os, sys
obj = sys.argv[1]
mans = sorted((os.stat(os.path.join(obj, m)).st_mtime_ns, m) for m in os.listdir(obj) if m.endswith(".objs"))
keys = open(os.path.join(obj, mans[-1][1])).read().split()
print(keys[-1])
PY
)"
rm -f "$WS_CAS4/obj/$WS_VICTIM.o"
PION_CACHE_DIR="$WS_CAS4" "$PIONC" build --jobs 4 -o "$TMP_DIR/ws_app4_evict" "$WS_DIR/app"
[ "$("$TMP_DIR/ws_app4_evict")" = "$WS_OUT_EARLY" ] || fail "ws rebuild after evicted chunk changed output"
[ -s "$WS_CAS4/obj/$WS_VICTIM.o" ] || fail "ws evicted chunk $WS_VICTIM.o was not rebuilt"

# 6f. Corrupt `.objs` manifest is rejected and rewritten cleanly.
for m in "$WS_CAS4/obj"/*.objs; do
  printf 'not-a-valid-key\n' > "$m"
done
PION_CACHE_DIR="$WS_CAS4" "$PIONC" build --jobs 4 -o "$TMP_DIR/ws_app4_corrupt" "$WS_DIR/app"
[ "$("$TMP_DIR/ws_app4_corrupt")" = "$WS_OUT_EARLY" ] || fail "ws rebuild after corrupt manifest changed output"

# 6g. `--emit-obj` on `big_dep` sharing the same CAS produces a single `.o`.
PION_CACHE_DIR="$WS_CAS4" "$PIONC" build --emit-obj "$TMP_DIR/big_dep_single.o" "$WS_DIR/big_dep"
[ -s "$TMP_DIR/big_dep_single.o" ] || fail "--emit-obj on big_dep did not emit a single .o"

# 6h. `--emit-staticlib` and `pionc test` both link all chunks of `big_dep` cleanly.
PION_CACHE_DIR="$WS_CAS4" "$PIONC" build --emit-staticlib "$TMP_DIR/libws_big.a" "$WS_DIR/app"
[ -s "$TMP_DIR/libws_big.a" ] || fail "--emit-staticlib on split workspace failed"
PION_CACHE_DIR="$WS_CAS4" "$PIONC" test --jobs 4 "$WS_DIR/app" > /dev/null

# 6i. `pionc cache prune` works cleanly with workspace `.objs` + chunk `.o`s.
PION_CACHE_DIR="$WS_CAS4" "$PIONC" cache prune > /dev/null

echo "[PASS] E2E p144_unit_chunk_action_cache"
