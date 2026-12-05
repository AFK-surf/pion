#!/bin/sh
# P144 E2E: unit action cache + QBE chunk splitting on both the multi-file
# (unit) build path and multi-package Native workspaces.
#   1. A unit whose SSA reaches the chunk threshold is cut into several QBE
#      chunk objects listed by its `obj/<unit key>.objs` (`objs-v2`) manifest;
#      the binary behaves exactly like the unsplit `--emit-ssa` build.
#   2. A warm rebuild reuses every chunk (no new objects).
#   3. Editing one function late OR early (with a new string literal & closure)
#      in the big unit recompiles only the chunks whose SSA changed.
#   4. A chunk object evicted, truncated (12 B), or bit-flipped behind the
#      manifest's back, or a corrupt/swapped manifest, self-heals cleanly.
#   5. A package without `main` keeps one object per unit.
#   6. Multi-package Native workspace (two parallel large deps `big_a`, `big_b`
#      + `app`):
#      - Real worker dispatch (`dag_worker_dispatched >= 1`), byte-identical
#        `.objs` and `.o` across `--jobs 1` vs `--jobs 4`.
#      - `$` inside `extern "C"` export/import symbol names stays unmangled.
#      - Warm rebuild hits 100% with zero QBE invocations.
#      - Late & early edits reuse unchanged chunks.
#      - Stale valid `.objs` swap, 12-byte truncated chunk, and same-size
#        bit-flipped chunk all self-heal on first rebuild.
#      - `--emit-staticlib -> --emit-obj -> --emit-staticlib` yields byte-identical
#        multi-member archives (`--emit-obj` CAS key isolation).
#      - `PION_KEEP_NATIVE_SSA=1` after a warm cache populates `ssa/*.ssa`
#        without leaving `*.ssa.tmp.*` in `obj/`.
#      - Concurrent low-quota build (`PION_CACHE_MAX_MB=1`) cannot evict chunks
#        pinned by an in-flight build paused before linking (POSIX FIFO).
#      - Newline in `PION_CACHE_DIR` succeeds identically on `--jobs 4` (POSIX).
set -eu

PIONC="${1:-}"
if [ -z "$PIONC" ]; then
  echo "usage: $0 <pionc>" >&2
  exit 1
fi
case "$PIONC" in
  /*|[A-Za-z]:/*|[A-Za-z]:\\*) ;;
  *) PIONC="$(pwd)/$PIONC" ;;
esac

IS_WIN=0
case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*) IS_WIN=1 ;;
esac

strip_cr() {
  tr -d '\r'
}

TMP_DIR="$(mktemp -d)"
trap 'chmod -R u+rwx "$TMP_DIR" 2>/dev/null || true; rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"
OBJ="$PION_CACHE_DIR/obj"

echo "=== E2E: p144_unit_chunk_action_cache ==="

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

# Helper python snippet for parsing and validating `objs-v2` manifests.
cat > "$TMP_DIR/objs_helper.py" <<'PY'
import hashlib, os

def parse_objs_v2(path, expect_unit_key=None):
    with open(path, "r", encoding="utf-8") as f:
        txt = f.read()
    nl = txt.find("\n")
    if nl <= 0:
        raise ValueError(f"missing header newline in {path}")
    hdr = txt[:nl].split("\t")
    body = txt[nl + 1:]
    if len(hdr) != 3 or hdr[0] != "objs-v2":
        raise ValueError(f"bad objs-v2 header in {path}: {hdr!r}")
    ukey, mac = hdr[1], hdr[2]
    if expect_unit_key is not None and ukey != expect_unit_key:
        raise ValueError(f"unit key mismatch: {ukey} != {expect_unit_key}")
    want_mac = hashlib.sha256(f"objs-v2|{ukey}|{body}".encode("utf-8")).hexdigest()
    if mac != want_mac:
        raise ValueError(f"mac mismatch in {path}: {mac} != {want_mac}")
    if not body.endswith("\n"):
        raise ValueError(f"missing trailing newline in {path}")
    entries = []
    for line in body[:-1].split("\n"):
        cols = line.split("\t")
        if len(cols) != 3:
            raise ValueError(f"bad entry in {path}: {line!r}")
        k, sz_s, sha = cols
        sz = int(sz_s)
        assert len(k) == 64 and sz >= 64 and len(sha) == 64
        entries.append((k, sz, sha))
    assert len(entries) >= 1
    return ukey, entries

def keys_of(path):
    _, entries = parse_objs_v2(path, expect_unit_key=os.path.basename(path)[:-5])
    return [k for k, _, _ in entries]
PY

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
  python3 - "$1" "${2:-0}" "${3:-}" "${4:-}" <<'PY'
import sys
last = int(sys.argv[1])
early = int(sys.argv[2])
pkg_tag = sys.argv[3]
dollar_mode = sys.argv[4]
n = 2400
out = []
if dollar_mode == "caller":
    # `dollar_sym` is an actual local `data $pion_str_*_hdr` symbol emitted in
    # this package's SSA (`"pad_0"`). Declaring `extern "C"` export/import
    # containing `$<dollar_sym>` proves QBE identifier scanning consumes
    # internal `$` as part of the token without mangling C ABI symbols.
    out.append(f'extern "C" fn c_imp_dollar(x : Int) -> Int = "ext${pkg_tag}"\n')
    out.append(f'pub extern "C" fn c_exp_dollar(x : Int) -> Int = "stable${pkg_tag}" {{\n  let _s = "pad_0"\n  x + 41 + _s.length() - 5\n}}\n')
    out.append('pub fn call_dollar_pair(x : Int) -> Int {\n  c_exp_dollar(x) + c_imp_dollar(x)\n}\n')
elif dollar_mode == "provider":
    out.append(f'pub extern "C" fn c_prov_dollar(x : Int) -> Int = "ext${pkg_tag}" {{\n  x + 17\n}}\n')
for k in range(n):
    vis = "pub " if k % 2 == 0 else ""
    c = last if k == n - 1 else k * 7 + 3
    extra = ""
    if k == 0 and early != 0:
        extra = f'  let f = fn(z : Int) -> Int {{ z + {early} }}; let _es = "early_edit_str_{early}"; acc = acc + f(_es.length())\n'
    out.append(f"""{vis}fn gen_{k}(x : Int) -> Int {{
  let s = "{dollar_mode}_gen_{k}_" + x.to_string()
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
  "$TMP_DIR/ref" | strip_cr
}

# 1. Cold build: the big unit is split, the binary matches the reference.
"$PIONC" build -o "$TMP_DIR/app1" "$TMP_DIR/app"
OUT1="$("$TMP_DIR/app1" | strip_cr)"
REF1="$(PION_CACHE_DIR="$TMP_DIR/cas_ref" ref_out)"
[ "$OUT1" = "$REF1" ] || fail "split build output ($OUT1) != unsplit reference ($REF1)"
python3 - "$OBJ" "$TMP_DIR" <<'PY'
import os, sys
sys.path.insert(0, sys.argv[2])
from objs_helper import parse_objs_v2
obj = sys.argv[1]
mans = [f for f in os.listdir(obj) if f.endswith(".objs")]
assert len(mans) == 2, f"expected 2 unit manifests, got {mans}"
counts = []
for m in mans:
    _, entries = parse_objs_v2(os.path.join(obj, m), expect_unit_key=m[:-5])
    counts.append(len(entries))
    for k, sz, _ in entries:
        p = os.path.join(obj, k + ".o")
        assert os.path.isfile(p) and os.path.getsize(p) == sz, f"manifest {m} bad chunk {k}.o"
counts.sort()
assert counts[0] == 1 and counts[1] >= 2, f"expected one split unit, chunk counts {counts}"
PY
N1="$(nobj)"
echo "cold: $OUT1, $N1 objects"

# 2. Warm rebuild: everything reused.
"$PIONC" build -o "$TMP_DIR/app2" "$TMP_DIR/app"
[ "$("$TMP_DIR/app2" | strip_cr)" = "$OUT1" ] || fail "warm rebuild output changed"
[ "$(nobj)" = "$N1" ] || fail "warm rebuild created objects ($N1 -> $(nobj))"

# 3. Edit the last function: only the chunks whose SSA changed recompile.
CHUNKS="$(python3 - "$OBJ" "$TMP_DIR" <<'PY'
import os, sys
sys.path.insert(0, sys.argv[2])
from objs_helper import keys_of
obj = sys.argv[1]
print(max(len(keys_of(os.path.join(obj, m))) for m in os.listdir(obj) if m.endswith(".objs")))
PY
)"
gen 12345 > "$TMP_DIR/app/gen.pion"
"$PIONC" build -o "$TMP_DIR/app3" "$TMP_DIR/app"
OUT3="$("$TMP_DIR/app3" | strip_cr)"
REF3="$(PION_CACHE_DIR="$TMP_DIR/cas_ref" ref_out)"
[ "$OUT3" = "$REF3" ] || fail "edited split build output ($OUT3) != unsplit reference ($REF3)"
[ "$OUT3" != "$OUT1" ] || fail "edit did not change the output"
NEW3=$(( $(nobj) - N1 ))
echo "edit: $OUT3, $NEW3 new objects for a unit of $CHUNKS chunks"
[ "$NEW3" -ge 1 ] && [ "$NEW3" -lt "$CHUNKS" ] || fail "edit recompiled $NEW3 objects, expected 1..$((CHUNKS - 1))"

# 3b. Edit the very first function (gen_0) with a brand-new string literal and
#     closure: per-function %tN/label numbering + content-addressed literals +
#     per-fn closure symbols keep later chunks byte-identical (1..2 new objects).
N3="$(nobj)"
gen 12345 77 > "$TMP_DIR/app/gen.pion"
"$PIONC" build -o "$TMP_DIR/app3b" "$TMP_DIR/app"
OUT3B="$("$TMP_DIR/app3b" | strip_cr)"
REF3B="$(PION_CACHE_DIR="$TMP_DIR/cas_ref" ref_out)"
[ "$OUT3B" = "$REF3B" ] || fail "early-edited split build output ($OUT3B) != unsplit reference ($REF3B)"
[ "$OUT3B" != "$OUT3" ] || fail "early edit did not change the output"
NEW3B=$(( $(nobj) - N3 ))
echo "early edit: $OUT3B, $NEW3B new objects for a unit of $CHUNKS chunks"
[ "$NEW3B" -ge 1 ] && [ "$NEW3B" -le 2 ] || fail "early edit recompiled $NEW3B objects, expected 1..2"
OUT3="$OUT3B"

# 4a. A chunk object evicted behind the manifest's back is rebuilt.
VICTIM="$(python3 - "$OBJ" "$TMP_DIR" <<'PY'
import os, sys
sys.path.insert(0, sys.argv[2])
from objs_helper import keys_of
obj = sys.argv[1]
mans = [m for m in os.listdir(obj) if m.endswith(".objs")]
mans.sort(key=lambda m: os.stat(os.path.join(obj, m)).st_mtime_ns)
for m in reversed(mans):
    keys = keys_of(os.path.join(obj, m))
    if len(keys) > 1:
        print(keys[-1])
        break
PY
)"
rm -f "$OBJ/$VICTIM.o"
"$PIONC" build -o "$TMP_DIR/app4" "$TMP_DIR/app"
[ "$("$TMP_DIR/app4" | strip_cr)" = "$OUT3" ] || fail "rebuild after a lost chunk object changed the output"
[ -s "$OBJ/$VICTIM.o" ] || fail "lost chunk object $VICTIM.o was not rebuilt"

# 4b. A corrupt manifest is a miss, never trusted.
for m in "$OBJ"/*.objs; do
  printf 'not-a-key\n' > "$m"
done
"$PIONC" build -o "$TMP_DIR/app5" "$TMP_DIR/app"
[ "$("$TMP_DIR/app5" | strip_cr)" = "$OUT3" ] || fail "rebuild after corrupt manifests changed the output"
python3 - "$OBJ" "$TMP_DIR" <<'PY'
import os, sys
sys.path.insert(0, sys.argv[2])
from objs_helper import parse_objs_v2
obj = sys.argv[1]
valid = []
for m in os.listdir(obj):
    if m.endswith(".objs"):
        try:
            parse_objs_v2(os.path.join(obj, m), expect_unit_key=m[:-5])
            valid.append(m)
        except Exception:
            pass
assert len(valid) == 2, f"expected the 2 current unit manifests rewritten as objs-v2, got {valid}"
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
python3 - "$LIB_CAS/obj" "$TMP_DIR" <<'PY'
import os, sys
sys.path.insert(0, sys.argv[2])
from objs_helper import keys_of
obj = sys.argv[1]
mans = [f for f in os.listdir(obj) if f.endswith(".objs")]
assert mans, "library build wrote no unit manifests"
for m in mans:
    keys = keys_of(os.path.join(obj, m))
    assert len(keys) == 1, f"library unit {m} was split: {keys}"
PY

# 6. Multi-package Native workspace with TWO parallel large deps (`big_a` &
#    `big_b`, forcing actual worker dispatch) plus small `app`, and `$` in
#    C ABI export/import symbols.
WS_DIR="$TMP_DIR/ws"
mkdir -p "$WS_DIR/big_a/src" "$WS_DIR/big_b/src" "$WS_DIR/app/src"
cat > "$WS_DIR/pion.toml" <<'TOML'
[workspace]
members = ["big_a", "big_b", "app"]
TOML
cat > "$WS_DIR/big_a/pion.toml" <<'TOML'
[package]
name = "big_a"
version = "0.1.0"
TOML
cat > "$WS_DIR/big_b/pion.toml" <<'TOML'
[package]
name = "big_b"
version = "0.1.0"
TOML
cat > "$WS_DIR/app/pion.toml" <<'TOML'
[package]
name = "app"
version = "0.1.0"

[dependencies]
big_a = { path = "../big_a" }
big_b = { path = "../big_b" }
TOML
cat > "$WS_DIR/app/src/main.pion" <<'PION'
import "big_a"
import "big_b"

pub fn main(world : World) -> Int {
  let argc = world_args(world).length()
  let a = big_a::gen_all(argc)
  let b = big_b::gen_all(argc)
  let d = big_a::call_dollar_pair(argc)
  io_println(world, "ws_a=" + a.to_string() + " ws_b=" + b.to_string() + " dollar=" + d.to_string())
  0
}

test "links split workspace deps and dollar C ABI" {
  if big_a::gen_all(1) <= 0 || big_b::gen_all(1) <= 0 {
    panic("expected positive gen_all")
  }
  if big_a::call_dollar_pair(5) != 68 {
    panic("unexpected dollar C ABI result")
  }
}
PION
DOLLAR_LOCAL_SYM="$(python3 - "$TMP_DIR/ref.ssa" <<'PY'
import re, sys
txt = open(sys.argv[1], "r", encoding="utf-8", errors="ignore").read()
m = re.search(r'\bdata \$(pion_str_[0-9a-zA-Z_]+_hdr)\b', txt)
assert m, "could not find local pion_str_*_hdr symbol in ref.ssa"
print(m.group(1))
PY
)"
gen 11 0 "$DOLLAR_LOCAL_SYM" "caller" > "$WS_DIR/big_a/src/lib.pion"
gen 19 0 "$DOLLAR_LOCAL_SYM" "provider" > "$WS_DIR/big_b/src/lib.pion"

WS_CAS4="$TMP_DIR/cas_ws4"
WS_CAS1="$TMP_DIR/cas_ws1"
WS_METRICS="$TMP_DIR/ws_scale.jsonl"
PION_SCALE_METRICS_OUT="$WS_METRICS" PION_CACHE_DIR="$WS_CAS4" "$PIONC" build --jobs 4 -o "$TMP_DIR/ws_app4" "$WS_DIR/app"
PION_CACHE_DIR="$WS_CAS1" "$PIONC" build --jobs 1 -o "$TMP_DIR/ws_app1" "$WS_DIR/app"
WS_OUT4="$("$TMP_DIR/ws_app4" | strip_cr)"
WS_OUT1="$("$TMP_DIR/ws_app1" | strip_cr)"
[ "$WS_OUT4" = "$WS_OUT1" ] || fail "ws --jobs 4 ($WS_OUT4) != --jobs 1 ($WS_OUT1)"
case "$WS_OUT4" in
  *"dollar=60"*) ;;
  *) fail "ws dollar C ABI output mismatch: $WS_OUT4" ;;
esac

# Verify actual worker dispatch on `--jobs 4` (2 parallel large deps),
# exact byte-for-byte parity of ALL `.objs` manifests AND ALL `.o` objects
# between `--jobs 4` and `--jobs 1`.
WS_CHUNKS="$(python3 - "$WS_CAS4/obj" "$WS_CAS1/obj" "$WS_METRICS" "$TMP_DIR" <<'PY'
import hashlib, json, os, sys
sys.path.insert(0, sys.argv[4])
from objs_helper import parse_objs_v2
o4, o1, mpath = sys.argv[1], sys.argv[2], sys.argv[3]
rows = [json.loads(line) for line in open(mpath) if line.strip()]
dispatched = sum(r.get("dag_worker_dispatched", 0) for r in rows)
assert dispatched >= 1, f"expected >= 1 dispatched workspace pkg worker, got {rows}"

m4 = sorted(f for f in os.listdir(o4) if f.endswith(".objs"))
m1 = sorted(f for f in os.listdir(o1) if f.endswith(".objs"))
assert len(m4) == 2 and m4 == m1, f"expected 2 matching .objs manifests, got j4={m4} j1={m1}"
total_chunks = 0
min_chunks = 999
for mf in m4:
    b4 = open(os.path.join(o4, mf), "rb").read()
    b1 = open(os.path.join(o1, mf), "rb").read()
    assert b4 == b1, f"manifest bytes differ between j4 and j1 for {mf}"
    _, entries = parse_objs_v2(os.path.join(o4, mf), expect_unit_key=mf[:-5])
    assert len(entries) >= 2, f"expected split manifest {mf}, got {len(entries)}"
    total_chunks += len(entries)
    if len(entries) < min_chunks:
        min_chunks = len(entries)

o4_all = sorted(f for f in os.listdir(o4) if f.endswith(".o"))
o1_all = sorted(f for f in os.listdir(o1) if f.endswith(".o"))
assert o4_all == o1_all and len(o4_all) == total_chunks + 1, f"expected {total_chunks+1} .o files, got j4={len(o4_all)} j1={len(o1_all)}"
for of in o4_all:
    h4 = hashlib.sha256(open(os.path.join(o4, of), "rb").read()).hexdigest()
    h1 = hashlib.sha256(open(os.path.join(o1, of), "rb").read()).hexdigest()
    assert h4 == h1, f"object bytes differ between j4 and j1 for {of}"
print(min_chunks)
PY
)"
WS_N1="$(ls -1 "$WS_CAS4/obj" | grep -c '\.o$' || true)"
echo "ws cold: $WS_OUT4, $WS_N1 objects (2 split deps, >= $WS_CHUNKS chunks each + 1 app)"

# Verify unmangled `$` C ABI symbols directly inside the split chunk objects.
python3 - "$WS_CAS4/obj" "$DOLLAR_LOCAL_SYM" <<'PY'
import os, sys
obj = sys.argv[1]
lsym = sys.argv[2].encode("ascii")
want_stable = b"stable$" + lsym
want_ext = b"ext$" + lsym
found_stable = False
found_ext = False
for f in os.listdir(obj):
    if not f.endswith(".o"):
        continue
    data = open(os.path.join(obj, f), "rb").read()
    assert b"stable$pion_pkg_u" not in data, f"mangled export symbol in {f}"
    assert b"ext$pion_pkg_u" not in data, f"mangled import symbol in {f}"
    if want_stable in data:
        found_stable = True
    if want_ext in data:
        found_ext = True
assert found_stable and found_ext, f"expected unmangled dollar symbols (stable={found_stable}, ext={found_ext})"
PY

# 6b. Warm workspace rebuild reuses 100% with ZERO QBE invocations.
PION_CAS_TRACE=1 PION_CACHE_DIR="$WS_CAS4" "$PIONC" build --jobs 4 -o "$TMP_DIR/ws_app4_warm" "$WS_DIR/app" 2>"$TMP_DIR/ws_warm.trace"
[ "$("$TMP_DIR/ws_app4_warm" | strip_cr)" = "$WS_OUT4" ] || fail "ws warm rebuild output changed"
WS_N_WARM="$(ls -1 "$WS_CAS4/obj" | grep -c '\.o$' || true)"
[ "$WS_N_WARM" = "$WS_N1" ] || fail "ws warm rebuild created objects ($WS_N1 -> $WS_N_WARM)"
if grep -q ' MISS ' "$TMP_DIR/ws_warm.trace"; then
  cat "$TMP_DIR/ws_warm.trace" >&2
  fail "ws warm rebuild had unexpected CAS MISS"
fi
if [ "$IS_WIN" -eq 0 ] && [ -n "${PION_QBE:-}" ] && [ -f "$PION_QBE" ]; then
  # Copy QBE to a non-executable path with the same content SHA-256:
  # cold build primes CAS, then chmod 0444 proves warm rebuild NEVER execs QBE.
  NOEXEC_QBE="$TMP_DIR/qbe_noexec"
  cp "$PION_QBE" "$NOEXEC_QBE"
  chmod 0755 "$NOEXEC_QBE"
  NOEXEC_CAS="$TMP_DIR/cas_noexec"
  PION_QBE="$NOEXEC_QBE" PION_CACHE_DIR="$NOEXEC_CAS" "$PIONC" build --jobs 4 -o "$TMP_DIR/ws_ne1" "$WS_DIR/app"
  chmod 0444 "$NOEXEC_QBE"
  PION_QBE="$NOEXEC_QBE" PION_CACHE_DIR="$NOEXEC_CAS" "$PIONC" build --jobs 4 -o "$TMP_DIR/ws_ne2" "$WS_DIR/app"
  [ "$("$TMP_DIR/ws_ne2" | strip_cr)" = "$WS_OUT4" ] || fail "warm zero-QBE rebuild output changed"
  chmod 0755 "$NOEXEC_QBE"
fi

# 6c. `--emit-staticlib -> --emit-obj -> --emit-staticlib` in a shared CAS must
#     produce byte-identical multi-member archives (CAS key isolation).
PION_CACHE_DIR="$WS_CAS4" "$PIONC" build --jobs 1 --emit-staticlib "$TMP_DIR/lib_a1.a" "$WS_DIR/big_a"
PION_CACHE_DIR="$WS_CAS4" "$PIONC" build --jobs 1 --emit-obj "$TMP_DIR/big_a_single.o" "$WS_DIR/big_a"
PION_CACHE_DIR="$WS_CAS4" "$PIONC" build --jobs 1 --emit-staticlib "$TMP_DIR/lib_a2.a" "$WS_DIR/big_a"
[ -s "$TMP_DIR/big_a_single.o" ] || fail "--emit-obj on big_a did not emit a single .o"
python3 - "$TMP_DIR/lib_a1.a" "$TMP_DIR/lib_a2.a" <<'PY'
import hashlib, sys
b1 = open(sys.argv[1], "rb").read()
b2 = open(sys.argv[2], "rb").read()
assert b1 == b2, f"staticlib archive changed after --emit-obj: {hashlib.sha256(b1).hexdigest()} != {hashlib.sha256(b2).hexdigest()}"
# Count ar member headers (each member ends its 60-byte header with b"`\n")
assert b1.startswith(b"!<arch>\n")
pos = 8
members = 0
while pos + 60 <= len(b1):
    hdr = b1[pos:pos + 60]
    assert hdr[58:60] == b"`\n", f"bad ar header at {pos}"
    name = hdr[0:16].decode("ascii", errors="ignore").strip()
    size = int(hdr[48:58].decode("ascii").strip())
    if name not in ("/", "//", "__.SYMDEF", "__.SYMDEF SORTED", "#1/16", "#1/20"):
        members += 1
    pos += 60 + size + (size & 1)
assert members >= 2, f"expected multi-member split staticlib archive, got {members} members"
PY

# 6d. Warm cache + `PION_KEEP_NATIVE_SSA=1` must populate `ssa/*.ssa` and leave
#     zero `*.ssa.tmp.*` files inside `obj/`.
PION_KEEP_NATIVE_SSA=1 PION_CACHE_DIR="$WS_CAS4" "$PIONC" build --jobs 4 -o "$TMP_DIR/ws_keep_ssa" "$WS_DIR/app"
[ "$("$TMP_DIR/ws_keep_ssa" | strip_cr)" = "$WS_OUT4" ] || fail "keep_native_ssa build output changed"
python3 - "$WS_CAS4" <<'PY'
import os, sys
cas = sys.argv[1]
ssas = [f for f in os.listdir(os.path.join(cas, "ssa")) if f.endswith(".ssa") and os.path.getsize(os.path.join(cas, "ssa", f)) > 0]
assert len(ssas) >= 3, f"expected >= 3 persisted .ssa files under PION_KEEP_NATIVE_SSA=1, got {ssas}"
bad_obj_tmps = [f for f in os.listdir(os.path.join(cas, "obj")) if ".ssa.tmp." in f]
assert not bad_obj_tmps, f"found leaked chunk temp files in obj/: {bad_obj_tmps}"
PY

# 6e. Late edit in `big_a`: only changed chunk(s) of `big_a` recompile; save
#     previous manifest to test stale-manifest swap rejection in 6f.
PREV_MANS="$(python3 - "$WS_CAS4/obj" <<'PY'
import os, sys
print(" ".join(sorted(f for f in os.listdir(sys.argv[1]) if f.endswith(".objs"))))
PY
)"
PREV_BIG_A_MAN="$(python3 - "$WS_CAS4/obj" "$TMP_DIR" "$DOLLAR_LOCAL_SYM" <<'PY'
import os, sys
sys.path.insert(0, sys.argv[2])
from objs_helper import keys_of
obj = sys.argv[1]
needle = b"stable$" + sys.argv[3].encode("ascii")
for m in sorted(f for f in os.listdir(obj) if f.endswith(".objs")):
    for k in keys_of(os.path.join(obj, m)):
        if needle in open(os.path.join(obj, k + ".o"), "rb").read():
            print(m)
            sys.exit(0)
sys.exit(1)
PY
)"
cp "$WS_CAS4/obj/$PREV_BIG_A_MAN" "$TMP_DIR/stale_big_a.objs"
WS_PREV_KEYS="$(python3 - "$WS_CAS4/obj/$PREV_BIG_A_MAN" "$TMP_DIR" <<'PY'
import sys
sys.path.insert(0, sys.argv[2])
from objs_helper import keys_of
print(" ".join(keys_of(sys.argv[1])))
PY
)"
gen 12345 0 "$DOLLAR_LOCAL_SYM" "caller" > "$WS_DIR/big_a/src/lib.pion"
PION_CACHE_DIR="$WS_CAS4" "$PIONC" build --jobs 4 -o "$TMP_DIR/ws_app4_edit" "$WS_DIR/app"
WS_OUT_EDIT="$("$TMP_DIR/ws_app4_edit" | strip_cr)"
[ "$WS_OUT_EDIT" != "$WS_OUT4" ] || fail "ws late edit did not change output"
CUR_BIG_A_MAN="$(python3 - "$WS_CAS4/obj" "$PREV_MANS" <<'PY'
import os, sys
obj = sys.argv[1]
prev = set(sys.argv[2].split())
added = sorted(f for f in os.listdir(obj) if f.endswith(".objs") and f not in prev)
assert len(added) == 1, f"expected 1 new .objs after editing big_a, got {added}"
print(added[0])
PY
)"
WS_NEW_EDIT="$(python3 - "$WS_CAS4/obj/$CUR_BIG_A_MAN" "$WS_PREV_KEYS" "$TMP_DIR" <<'PY'
import sys
sys.path.insert(0, sys.argv[3])
from objs_helper import keys_of
prev = set(sys.argv[2].split())
cur = keys_of(sys.argv[1])
print(len([k for k in cur if k not in prev]))
PY
)"
echo "ws late edit: $WS_OUT_EDIT, $WS_NEW_EDIT new chunks in big_a"
[ "$WS_NEW_EDIT" -ge 1 ] && [ "$WS_NEW_EDIT" -lt "$WS_CHUNKS" ] || fail "ws late edit recompiled $WS_NEW_EDIT chunks, expected 1..$((WS_CHUNKS - 1))"

# 6f. Stale valid `.objs` manifest from previous version copied onto current
#     package key MUST be rejected (never silently link old code!).
cp "$TMP_DIR/stale_big_a.objs" "$WS_CAS4/obj/$CUR_BIG_A_MAN"
PION_CACHE_DIR="$WS_CAS4" "$PIONC" build --jobs 4 -o "$TMP_DIR/ws_app4_stale_swap" "$WS_DIR/app"
[ "$("$TMP_DIR/ws_app4_stale_swap" | strip_cr)" = "$WS_OUT_EDIT" ] || fail "stale .objs manifest silently linked old code!"

# 6g. Early edit in `big_a` (new string literal + closure): <= 2 chunks recompile.
PREV_MANS2="$(python3 - "$WS_CAS4/obj" <<'PY'
import os, sys
print(" ".join(sorted(f for f in os.listdir(sys.argv[1]) if f.endswith(".objs"))))
PY
)"
WS_PREV_KEYS2="$(python3 - "$WS_CAS4/obj/$CUR_BIG_A_MAN" "$TMP_DIR" <<'PY'
import sys
sys.path.insert(0, sys.argv[2])
from objs_helper import keys_of
print(" ".join(keys_of(sys.argv[1])))
PY
)"
gen 12345 77 "$DOLLAR_LOCAL_SYM" "caller" > "$WS_DIR/big_a/src/lib.pion"
PION_CACHE_DIR="$WS_CAS4" "$PIONC" build --jobs 4 -o "$TMP_DIR/ws_app4_early" "$WS_DIR/app"
WS_OUT_EARLY="$("$TMP_DIR/ws_app4_early" | strip_cr)"
[ "$WS_OUT_EARLY" != "$WS_OUT_EDIT" ] || fail "ws early edit did not change output"
EARLY_MAN="$(python3 - "$WS_CAS4/obj" "$PREV_MANS2" <<'PY'
import os, sys
obj = sys.argv[1]
prev = set(sys.argv[2].split())
added = sorted(f for f in os.listdir(obj) if f.endswith(".objs") and f not in prev)
assert len(added) == 1, f"expected 1 new .objs after early-editing big_a, got {added}"
print(added[0])
PY
)"
WS_NEW_EARLY="$(python3 - "$WS_CAS4/obj/$EARLY_MAN" "$WS_PREV_KEYS2" "$TMP_DIR" <<'PY'
import sys
sys.path.insert(0, sys.argv[3])
from objs_helper import keys_of
prev = set(sys.argv[2].split())
cur = keys_of(sys.argv[1])
print(len([k for k in cur if k not in prev]))
PY
)"
echo "ws early edit: $WS_OUT_EARLY, $WS_NEW_EARLY new chunks in big_a"
[ "$WS_NEW_EARLY" -ge 1 ] && [ "$WS_NEW_EARLY" -le 2 ] || fail "ws early edit recompiled $WS_NEW_EARLY chunks, expected 1..2"

# 6h. Evicted chunk, 12-byte truncated chunk, AND same-size 1-byte bit-flipped
#     chunk MUST all self-heal on the very first rebuild!
WS_VICTIM="$(python3 - "$WS_CAS4/obj/$EARLY_MAN" "$TMP_DIR" <<'PY'
import sys
sys.path.insert(0, sys.argv[2])
from objs_helper import keys_of
print(keys_of(sys.argv[1])[-1])
PY
)"
rm -f "$WS_CAS4/obj/$WS_VICTIM.o"
PION_CACHE_DIR="$WS_CAS4" "$PIONC" build --jobs 4 -o "$TMP_DIR/ws_app4_evict" "$WS_DIR/app"
[ "$("$TMP_DIR/ws_app4_evict" | strip_cr)" = "$WS_OUT_EARLY" ] || fail "ws rebuild after evicted chunk changed output"
[ -s "$WS_CAS4/obj/$WS_VICTIM.o" ] || fail "ws evicted chunk $WS_VICTIM.o was not rebuilt"

# 12-byte truncation self-heal:
printf '123456789012' > "$WS_CAS4/obj/$WS_VICTIM.o"
PION_CACHE_DIR="$WS_CAS4" "$PIONC" build --jobs 4 -o "$TMP_DIR/ws_app4_trunc" "$WS_DIR/app"
[ "$("$TMP_DIR/ws_app4_trunc" | strip_cr)" = "$WS_OUT_EARLY" ] || fail "ws rebuild after 12B truncated chunk failed"
python3 - "$WS_CAS4/obj/$WS_VICTIM.o" <<'PY'
import os, sys
assert os.path.getsize(sys.argv[1]) >= 64, "truncated chunk did not self-heal"
PY

# Same-size 1-byte bit-flip self-heal:
python3 - "$WS_CAS4/obj/$WS_VICTIM.o" <<'PY'
import sys
p = sys.argv[1]
b = bytearray(open(p, "rb").read())
b[0] ^= 0xFF
open(p, "wb").write(b)
PY
PION_CACHE_DIR="$WS_CAS4" "$PIONC" build --jobs 4 -o "$TMP_DIR/ws_app4_flip" "$WS_DIR/app"
[ "$("$TMP_DIR/ws_app4_flip" | strip_cr)" = "$WS_OUT_EARLY" ] || fail "ws rebuild after same-size bit-flipped chunk failed"
# Verify the rewritten `objs-v2` manifest SHA matches the actual disk `.o` SHA
# (no stale in-process sha_memo written back) AND the immediate next rebuild is
# a 100% warm HIT (zero QBE invocations).
python3 - "$WS_CAS4/obj" "$EARLY_MAN" "$TMP_DIR" <<'PY'
import hashlib, os, sys
sys.path.insert(0, sys.argv[3])
from objs_helper import parse_objs_v2
obj, man = sys.argv[1], sys.argv[2]
_, entries = parse_objs_v2(os.path.join(obj, man), expect_unit_key=man[:-5])
for k, sz, sha in entries:
    p = os.path.join(obj, k + ".o")
    data = open(p, "rb").read()
    assert len(data) == sz, f"manifest size mismatch for {k}: {len(data)} != {sz}"
    got_sha = hashlib.sha256(data).hexdigest()
    assert got_sha == sha, f"manifest sha mismatch for {k}: {got_sha} != {sha}"
PY
rm -f "$WS_CAS4/bin"/*
WARM_AFTER_FLIP="$(PION_CAS_TRACE=1 PION_CACHE_DIR="$WS_CAS4" "$PIONC" build --jobs 4 -o "$TMP_DIR/ws_app4_flip_warm" "$WS_DIR/app" 2>&1)"
echo "$WARM_AFTER_FLIP" | grep -q 'pkg=big_a HIT' || fail "expected big_a HIT immediately after bit-flip heal, got: $WARM_AFTER_FLIP"
echo "$WARM_AFTER_FLIP" | grep -q 'pkg=big_b HIT' || fail "expected big_b HIT immediately after bit-flip heal, got: $WARM_AFTER_FLIP"
! echo "$WARM_AFTER_FLIP" | grep -q 'pkg=.*MISS' || fail "unexpected pkg MISS after bit-flip heal: $WARM_AFTER_FLIP"

# 6h2. Coexisting missing chunk + same-size bit-flipped chunk under the SAME
#      package key MUST both self-heal in a single rebuild (no `all_ok &&` short-circuit).
python3 - "$WS_CAS4/obj" "$EARLY_MAN" "$TMP_DIR" <<'PY'
import os, sys
sys.path.insert(0, sys.argv[3])
from objs_helper import keys_of
obj, man = sys.argv[1], sys.argv[2]
ks = keys_of(os.path.join(obj, man))
assert len(ks) >= 2
os.remove(os.path.join(obj, ks[0] + ".o"))
p1 = os.path.join(obj, ks[1] + ".o")
b = bytearray(open(p1, "rb").read())
b[0] ^= 0xFF
open(p1, "wb").write(b)
PY
PION_CACHE_DIR="$WS_CAS4" "$PIONC" build --jobs 4 -o "$TMP_DIR/ws_app4_coexist" "$WS_DIR/app"
[ "$("$TMP_DIR/ws_app4_coexist" | strip_cr)" = "$WS_OUT_EARLY" ] || fail "ws rebuild after coexisting missing+bit-flipped chunks failed"
rm -f "$WS_CAS4/bin"/*
WARM_AFTER_COEXIST="$(PION_CAS_TRACE=1 PION_CACHE_DIR="$WS_CAS4" "$PIONC" build --jobs 4 -o "$TMP_DIR/ws_app4_coexist_warm" "$WS_DIR/app" 2>&1)"
echo "$WARM_AFTER_COEXIST" | grep -q 'pkg=big_a HIT' || fail "expected big_a HIT after coexisting heal, got: $WARM_AFTER_COEXIST"
! echo "$WARM_AFTER_COEXIST" | grep -q 'pkg=.*MISS' || fail "unexpected pkg MISS after coexisting heal: $WARM_AFTER_COEXIST"

# 6h3. Cross-pkg-key incremental reuse with a 128-byte truncated unchanged chunk:
#      truncating chunk 1 (>= 64 B) and then editing the LAST function of big_a
#      changes pkg_key; `.cmeta` verification MUST reject the 128 B corrupt chunk
#      and recompile it on the very first build instead of baking 128 into objs-v2.
TRUNC_CHUNK="$(python3 - "$WS_CAS4/obj" "$EARLY_MAN" "$TMP_DIR" <<'PY'
import os, sys
sys.path.insert(0, sys.argv[3])
from objs_helper import keys_of
obj, man = sys.argv[1], sys.argv[2]
ks = keys_of(os.path.join(obj, man))
target = ks[1] if len(ks) > 2 else ks[0]
p = os.path.join(obj, target + ".o")
orig_sz = os.path.getsize(p)
assert orig_sz > 1024, f"expected large chunk, got {orig_sz}"
with open(p, "r+b") as f:
    f.truncate(128)
print(target)
PY
)"
PREV_MANS3="$(python3 - "$WS_CAS4/obj" <<'PY'
import os, sys
print(" ".join(sorted(f for f in os.listdir(sys.argv[1]) if f.endswith(".objs"))))
PY
)"
gen 54321 77 "$DOLLAR_LOCAL_SYM" "caller" > "$WS_DIR/big_a/src/lib.pion"
PION_CACHE_DIR="$WS_CAS4" "$PIONC" build --jobs 4 -o "$TMP_DIR/ws_app4_xpkg_trunc" "$WS_DIR/app"
WS_OUT_XPKG="$("$TMP_DIR/ws_app4_xpkg_trunc" | strip_cr)"
[ "$WS_OUT_XPKG" != "$WS_OUT_EARLY" ] || fail "cross-pkg-key edit did not change output"
python3 - "$WS_CAS4/obj" "$PREV_MANS3" "$TRUNC_CHUNK" "$TMP_DIR" <<'PY'
import hashlib, os, sys
sys.path.insert(0, sys.argv[4])
from objs_helper import parse_objs_v2
obj, prev_s, trunc_k = sys.argv[1], sys.argv[2], sys.argv[3]
prev = set(prev_s.split())
added = sorted(f for f in os.listdir(obj) if f.endswith(".objs") and f not in prev)
assert len(added) == 1, f"expected 1 new .objs after cross-pkg-key edit, got {added}"
_, entries = parse_objs_v2(os.path.join(obj, added[0]), expect_unit_key=added[0][:-5])
found = False
for k, sz, sha in entries:
    p = os.path.join(obj, k + ".o")
    data = open(p, "rb").read()
    assert len(data) == sz and hashlib.sha256(data).hexdigest() == sha
    if k == trunc_k:
        assert sz > 1024, f"128 B truncated chunk {k} was accepted into new manifest! sz={sz}"
        found = True
assert found, f"expected healed chunk {trunc_k} in new manifest {added[0]}"
PY
echo "ws cross-pkg-key 128B truncated chunk self-heal: PASS"
# Restore big_a to (12345, 77) for the remaining sections expecting WS_OUT_EARLY.
gen 12345 77 "$DOLLAR_LOCAL_SYM" "caller" > "$WS_DIR/big_a/src/lib.pion"

# 6i. `pionc test` and `pionc cache prune` work cleanly with split workspaces.
PION_CACHE_DIR="$WS_CAS4" "$PIONC" test --jobs 4 "$WS_DIR/app" > /dev/null
PION_CACHE_DIR="$WS_CAS4" "$PIONC" cache prune > /dev/null

# 6j. POSIX-only: concurrent low-quota build (`PION_CACHE_MAX_MB=1`) MUST NOT
#     evict chunks published by an in-flight build paused before linking.
if [ "$IS_WIN" -eq 0 ] && command -v mkfifo >/dev/null 2>&1; then
  PIN_CAS="$TMP_DIR/cas_pin_race"
  BAR_DIR="$TMP_DIR/sf_barrier"
  EVICT_DIR="$TMP_DIR/evictor_pkg"
  mkdir -p "$PIN_CAS" "$BAR_DIR" "$EVICT_DIR/src"
  cat > "$EVICT_DIR/pion.toml" <<'TOML'
[package]
name = "evictor_pkg"
version = "0.1.0"
TOML
  cat > "$EVICT_DIR/src/main.pion" <<'PION'
pub fn main(world : World) -> Int {
  io_println(world, "evictor_ok")
  0
}
PION
  mkfifo "$BAR_DIR/ready.fifo" "$BAR_DIR/release.fifo"
  PION_TEST_CAS_SF_BARRIER="$BAR_DIR" \
  PION_TEST_CAS_SF_BARRIER_PKG="app" \
  PION_CACHE_DIR="$PIN_CAS" \
    "$PIONC" build --jobs 4 -o "$TMP_DIR/ws_pin_a" "$WS_DIR/app" >"$TMP_DIR/pin_a.out" 2>"$TMP_DIR/pin_a.err" &
  PIN_A_PID="$!"
  # Wait until Build A finishes compiling big_a & big_b chunks and pauses before `app`.
  read -r _PA_PID < "$BAR_DIR/ready.fifo"
  # Verify Build A already flushed its chunk keys to a live persistent pin file.
  python3 - "$PIN_CAS/pins" <<'PY'
import os, sys
pdir = sys.argv[1]
pins = [f for f in os.listdir(pdir) if f.endswith(".pin") and os.path.getsize(os.path.join(pdir, f)) > 0]
assert pins, f"expected non-empty persistent .pin file before link, got {os.listdir(pdir)}"
PY
  # Run a concurrent low-quota build B on the same workspace + CAS (1 MiB cap,
  # singleflight disabled on B so B does not block on A's paused `app` lock),
  # plus a 1 MiB `evictor_pkg` build and `cache prune` to force aggressive eviction.
  PION_CAS_SINGLEFLIGHT=0 PION_CACHE_MAX_MB=1 PION_CACHE_DIR="$PIN_CAS" \
    "$PIONC" build --jobs 4 -o "$TMP_DIR/ws_pin_b" "$WS_DIR/app" >"$TMP_DIR/pin_b.out" 2>"$TMP_DIR/pin_b.err"
  PION_CACHE_MAX_MB=1 PION_CACHE_DIR="$PIN_CAS" \
    "$PIONC" build --jobs 2 -o "$TMP_DIR/ws_pin_ev" "$EVICT_DIR" >"$TMP_DIR/pin_ev.out" 2>"$TMP_DIR/pin_ev.err"
  PION_CACHE_MAX_MB=1 PION_CACHE_DIR="$PIN_CAS" \
    "$PIONC" cache prune > /dev/null
  # Release Build A; all of A's chunks must still be pinned and present for linking!
  printf 'go\n' > "$BAR_DIR/release.fifo"
  if ! wait "$PIN_A_PID"; then
    cat "$TMP_DIR/pin_a.err" >&2
    fail "concurrent low-quota build evicted pinned chunks of in-flight build A"
  fi
  [ "$("$TMP_DIR/ws_pin_a" | strip_cr)" = "$WS_OUT_EARLY" ] || fail "in-flight pinned build A output mismatch"
  echo "ws concurrent low-quota pin protection: PASS"

  # 6j2. Read-only `pins/` (`chmod 555`, `obj/` still writable): Build A MUST NOT
  #      publish unpinned shared chunks/manifests or lose link inputs to a
  #      concurrent `PION_CACHE_MAX_MB=1` evictor B.
  RO_PIN_CAS="$TMP_DIR/cas_ro_pins"
  RO_BAR_DIR="$TMP_DIR/sf_barrier_ro"
  mkdir -p "$RO_PIN_CAS/pins" "$RO_BAR_DIR"
  chmod 555 "$RO_PIN_CAS/pins"
  mkfifo "$RO_BAR_DIR/ready.fifo" "$RO_BAR_DIR/release.fifo"
  PION_TEST_CAS_SF_BARRIER="$RO_BAR_DIR" \
  PION_TEST_CAS_SF_BARRIER_PKG="app" \
  PION_CACHE_DIR="$RO_PIN_CAS" \
    "$PIONC" build --jobs 4 -o "$TMP_DIR/ws_ro_pin_a" "$WS_DIR/app" >"$TMP_DIR/ro_pin_a.out" 2>"$TMP_DIR/ro_pin_a.err" &
  RO_A_PID="$!"
  read -r _RO_PID < "$RO_BAR_DIR/ready.fifo"
  # While Build A is paused, verify NO unpinned `.o`/`.objs` were published to shared obj/.
  python3 - "$RO_PIN_CAS/obj" <<'PY'
import os, sys
d = sys.argv[1]
if os.path.isdir(d):
    shared = [f for f in os.listdir(d) if (f.endswith(".o") or f.endswith(".objs")) and ".tmp." not in f]
    assert shared == [], f"read-only pins/ published unpinned shared objects: {shared}"
PY
  if ! PION_CACHE_MAX_MB=1 PION_CACHE_DIR="$RO_PIN_CAS" \
    "$PIONC" build --jobs 2 -o "$TMP_DIR/ws_ro_pin_ev" "$EVICT_DIR" >"$TMP_DIR/ro_pin_ev.out" 2>"$TMP_DIR/ro_pin_ev.err"; then
    printf 'go\n' > "$RO_BAR_DIR/release.fifo" || true
    wait "$RO_A_PID" || true
    cat "$TMP_DIR/ro_pin_ev.err" >&2
    cat "$TMP_DIR/ro_pin_a.err" >&2
    fail "read-only pins/ evictor build B failed"
  fi
  if ! PION_CACHE_MAX_MB=1 PION_CACHE_DIR="$RO_PIN_CAS" \
    "$PIONC" cache prune >"$TMP_DIR/ro_prune.out" 2>"$TMP_DIR/ro_prune.err"; then
    printf 'go\n' > "$RO_BAR_DIR/release.fifo" || true
    wait "$RO_A_PID" || true
    cat "$TMP_DIR/ro_prune.err" >&2
    fail "read-only pins/ cache prune failed"
  fi
  printf 'go\n' > "$RO_BAR_DIR/release.fifo"
  if ! wait "$RO_A_PID"; then
    cat "$TMP_DIR/ro_pin_a.err" >&2
    chmod 755 "$RO_PIN_CAS/pins"
    fail "read-only pins/ build A failed after concurrent low-quota eviction"
  fi
  chmod 755 "$RO_PIN_CAS/pins"
  [ "$("$TMP_DIR/ws_ro_pin_a" | strip_cr)" = "$WS_OUT_EARLY" ] || fail "read-only pins/ build A output mismatch"
  python3 - "$RO_PIN_CAS/obj" <<'PY'
import os, sys
d = sys.argv[1]
if os.path.isdir(d):
    left = [f for f in os.listdir(d) if ".tmp." in f]
    assert left == [], f"read-only pins/ build A leaked private temp objects: {left}"
PY
  echo "ws read-only pins/ private fallback under low-quota eviction: PASS"

  # 6j3. Multi-file unit (`nw > 1`, `--jobs 4`) concurrent low-quota FIFO test:
  #      pause Build A right before linking via a `CC` wrapper while Build B
  #      aggressively prunes the shared CAS at 1 MiB.
  UNIT_PIN_CAS="$TMP_DIR/cas_unit_pin"
  UNIT_BAR="$TMP_DIR/unit_bar"
  mkdir -p "$UNIT_PIN_CAS" "$UNIT_BAR"
  mkfifo "$UNIT_BAR/ready.fifo" "$UNIT_BAR/release.fifo"
  REAL_CC="${CC:-cc}"
  cat > "$TMP_DIR/cc_barrier.sh" <<CCWRAP
#!/bin/sh
if [ -n "\${UNIT_CC_BARRIER:-}" ] && [ ! -f "\$UNIT_CC_BARRIER/fired" ]; then
  for _a in "\$@"; do
    case "\$_a" in
      *"$UNIT_PIN_CAS/obj/"*.o)
        : > "\$UNIT_CC_BARRIER/fired"
        printf 'cc_ready\n' > "\$UNIT_CC_BARRIER/ready.fifo"
        cat "\$UNIT_CC_BARRIER/release.fifo" > /dev/null
        break
        ;;
    esac
  done
fi
exec "$REAL_CC" "\$@"
CCWRAP
  chmod +x "$TMP_DIR/cc_barrier.sh"
  UNIT_CC_BARRIER="$UNIT_BAR" CC="$TMP_DIR/cc_barrier.sh" PION_CACHE_DIR="$UNIT_PIN_CAS" \
    "$PIONC" build --jobs 4 -o "$TMP_DIR/unit_pin_a" "$TMP_DIR/app" >"$TMP_DIR/unit_pin_a.out" 2>"$TMP_DIR/unit_pin_a.err" &
  UNIT_A_PID="$!"
  read -r _UA < "$UNIT_BAR/ready.fifo"
  PION_CACHE_MAX_MB=1 PION_CACHE_DIR="$UNIT_PIN_CAS" \
    "$PIONC" build --jobs 2 -o "$TMP_DIR/unit_pin_ev" "$EVICT_DIR" >"$TMP_DIR/unit_pin_ev.out" 2>"$TMP_DIR/unit_pin_ev.err"
  PION_CACHE_MAX_MB=1 PION_CACHE_DIR="$UNIT_PIN_CAS" \
    "$PIONC" cache prune > /dev/null
  printf 'go\n' > "$UNIT_BAR/release.fifo"
  if ! wait "$UNIT_A_PID"; then
    cat "$TMP_DIR/unit_pin_a.err" >&2
    fail "multi-file unit nw>1 build A lost chunks under concurrent low-quota eviction"
  fi
  [ "$("$TMP_DIR/unit_pin_a" | strip_cr)" = "$OUT3" ] || fail "multi-file unit nw>1 pinned build A output mismatch"
  echo "multi-file unit nw>1 concurrent low-quota pin protection: PASS"
fi

# 6k. POSIX-only: embedded newline in `PION_CACHE_DIR` succeeds on `--jobs 4`.
if [ "$IS_WIN" -eq 0 ]; then
  NL_CAS="$(printf '%s/cas_nl\npart2' "$TMP_DIR")"
  mkdir -p "$NL_CAS"
  PION_CACHE_DIR="$NL_CAS" "$PIONC" build --jobs 4 --emit-staticlib "$TMP_DIR/lib_nl.a" "$WS_DIR/big_a"
  [ -s "$TMP_DIR/lib_nl.a" ] || fail "newline PION_CACHE_DIR failed on --jobs 4"
  echo "ws newline PION_CACHE_DIR --jobs 4: PASS"
fi

echo "[PASS] E2E p144_unit_chunk_action_cache"
