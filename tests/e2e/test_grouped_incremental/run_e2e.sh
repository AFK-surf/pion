#!/bin/sh
# End-to-end soundness and incremental reuse tests for grouped `pionc test`:
#   1. Cold run of a >16-file package with `[dev-dependencies]`.
#   2. Warm single prod file body edit: asserts partial check (`checked < total`),
#      unit reuse (`units ... made < total`), chunk reuse, and updated output.
#   3. Warm single test file body edit: asserts incremental check, unit reuse,
#      and updated output.
#   4. Add, rename, and delete `test` declarations: test list updates accurately.
#   5. Flip the sole `World` test (`world_sig` false -> true -> false).
#   6. Production file referencing a `[dev-dependencies]` crate fails with E_TYPE_MISMATCH.
#   7. Test symbol conflicting with an `extern "C"` symbol fails with E_DUP_DEF.
#   8. Corrupt chunk `.o` and single-package `.o` both self-heal cleanly.
#   9. `--jobs 1` and `--jobs 4` produce identical test results.
#
# Usage: sh tests/e2e/test_grouped_incremental/run_e2e.sh <pionc>
set -eu
export PION_NO_TEST_CACHE=1
. "$(dirname -- "$0")/../lib.sh"

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  *) PIONC="$(CDPATH= cd -- "$(dirname -- "$PIONC")" && pwd)/$(basename -- "$PIONC")" ;;
esac

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

fail() {
  echo "FAIL (test_grouped_incremental): $*" >&2
  exit 1
}

CAS="$TMP_DIR/cas"
WS="$TMP_DIR/ws"
mkdir -p "$CAS" "$WS/dep/src" "$WS/devdep/src" "$WS/app/src"
export PION_CACHE_DIR="$CAS"

wf > "$WS/pion.toml" <<'EOF'
[workspace]
members = ["dep", "devdep", "app"]
EOF

wf > "$WS/dep/pion.toml" <<'EOF'
[package]
name = "dep"
version = "0.1.0"
EOF
wf > "$WS/dep/src/lib.pion" <<'EOF'
pub fn base_val() -> Int { 10 }
EOF

wf > "$WS/devdep/pion.toml" <<'EOF'
[package]
name = "devdep"
version = "0.1.0"
EOF
wf > "$WS/devdep/src/lib.pion" <<'EOF'
pub fn dev_val() -> Int { 7 }
EOF

wf > "$WS/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
dep = { path = "../dep" }

[dev-dependencies]
devdep = { path = "../devdep" }
EOF

# 18 production files + 6 test files = 24 files (> PKG_GROUP_THRESHOLD=16).
i=0
while [ "$i" -lt 18 ]; do
  wf > "$WS/app/src/m${i}.pion" <<EOF
pub fn val_${i}(x : Int) -> Int {
  let mut acc = x + ${i}
  for k in 0..<3 {
    acc = acc + k
  }
  acc
}
EOF
  i=$((i + 1))
done

wf > "$WS/app/src/app.pion" <<'EOF'
import "dep"
pub fn total() -> Int {
  dep::base_val() + val_0(1) + val_1(1)
}
EOF

j=0
while [ "$j" -lt 5 ]; do
  wf > "$WS/app/src/t${j}_test.pion" <<EOF
test "t_${j}" {
  let mut acc = val_${j}(2)
  for k in 0..<3 {
    acc = acc + k
  }
  if acc != val_${j}(2) + 3 { panic("t_${j}") }
}
EOF
  j=$((j + 1))
done

wf > "$WS/app/src/dev_use_test.pion" <<'EOF'
import "devdep"
test "uses_devdep" {
  if devdep::dev_val() != 7 { panic("dev") }
}
test "checks_m5" {
  if val_5(0) != 8 { panic("m5_init") }
}
EOF

cd "$WS"

echo "=== 1. Cold grouped test run ==="
OUT="$TMP_DIR/out1.txt"
PION_CAS_TRACE=1 "$PIONC" test app > "$OUT" 2>&1 || { cat "$OUT" >&2; fail "cold run failed"; }
grep -q "7 passed; 0 failed" "$OUT" || { cat "$OUT" >&2; fail "cold run count mismatch"; }
grep -q "\[cas\] units=app made=" "$OUT" || { cat "$OUT" >&2; fail "cold run did not use grouped units"; }

echo "=== 2. Warm single prod file edit (partial check + unit reuse + chunk hit) ==="
python3 - "$WS/app/src/m5.pion" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
s = s.replace("let mut acc = x + 5", "let mut acc = x + 15", 1)
open(p, "w").write(s)
PY
# Expect checks_m5 to fail with old expectation (8 != 18) and confirm partial reuse!
OUT="$TMP_DIR/out2.txt"
if PION_CAS_TRACE=1 "$PIONC" test app > "$OUT" 2>&1; then
  cat "$OUT" >&2
  fail "prod edit did not trigger expected failure in checks_m5"
fi
python3 - "$OUT" <<'PY'
import re, sys
txt = open(sys.argv[1]).read()
m_chk = re.search(r"\[cas\] checked=app files=(\d+)/(\d+)", txt)
assert m_chk and int(m_chk.group(1)) < int(m_chk.group(2)), f"expected partial check: {txt}"
m_u = re.search(r"\[cas\] units=app made=(\d+)/(\d+)", txt)
assert m_u and int(m_u.group(1)) < int(m_u.group(2)), f"expected unit reuse: {txt}"
m_c = re.search(r"\[cas\] test=app chunks=(\d+) hit=(\d+) miss=(\d+)", txt)
assert m_c and int(m_c.group(2)) > 0, f"expected chunk hit: {txt}"
assert "m5_init" in txt, f"expected m5_init panic: {txt}"
print(f"  prod edit: checked={m_chk.group(1)}/{m_chk.group(2)} units={m_u.group(1)}/{m_u.group(2)} chunks_hit={m_c.group(2)}/{m_c.group(1)}")
PY

echo "=== 3. Warm single test file edit ==="
python3 - "$WS/app/src/dev_use_test.pion" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
s = s.replace("if val_5(0) != 8 { panic(\"m5_init\") }", "if val_5(0) != 18 { panic(\"m5_updated\") }", 1)
open(p, "w").write(s)
PY
OUT="$TMP_DIR/out3.txt"
PION_CAS_TRACE=1 "$PIONC" test app > "$OUT" 2>&1 || { cat "$OUT" >&2; fail "test edit failed"; }
grep -q "7 passed; 0 failed" "$OUT" || { cat "$OUT" >&2; fail "test edit count mismatch"; }
python3 - "$OUT" <<'PY'
import re, sys
txt = open(sys.argv[1]).read()
m_chk = re.search(r"\[cas\] checked=app files=(\d+)/(\d+)", txt)
assert m_chk and int(m_chk.group(1)) < int(m_chk.group(2)), f"expected partial check: {txt}"
m_u = re.search(r"\[cas\] units=app made=(\d+)/(\d+)", txt)
assert m_u and int(m_u.group(1)) < int(m_u.group(2)), f"expected unit reuse: {txt}"
print(f"  test edit: checked={m_chk.group(1)}/{m_chk.group(2)} units={m_u.group(1)}/{m_u.group(2)}")
PY

echo "=== 4. Add, rename, and delete test declarations ==="
wf >> "$WS/app/src/dev_use_test.pion" <<'EOF'
test "added_test" {
  if val_0(0) != 3 { panic("added") }
}
EOF
OUT="$TMP_DIR/out4a.txt"
"$PIONC" test app > "$OUT" 2>&1 || { cat "$OUT" >&2; fail "add test failed"; }
grep -q "8 passed; 0 failed" "$OUT" || { cat "$OUT" >&2; fail "add test count mismatch"; }

python3 - "$WS/app/src/dev_use_test.pion" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read().replace('test "added_test"', 'test "renamed_test"', 1)
open(p, "w").write(s)
PY
OUT="$TMP_DIR/out4b.txt"
"$PIONC" test --filter renamed_test app > "$OUT" 2>&1 || { cat "$OUT" >&2; fail "rename test failed"; }
grep -q "1 passed; 0 failed" "$OUT" || { cat "$OUT" >&2; fail "rename test count mismatch"; }

python3 - "$WS/app/src/dev_use_test.pion" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
idx = s.index('test "renamed_test"')
open(p, "w").write(s[:idx])
PY
OUT="$TMP_DIR/out4c.txt"
"$PIONC" test app > "$OUT" 2>&1 || { cat "$OUT" >&2; fail "delete test failed"; }
grep -q "7 passed; 0 failed" "$OUT" || { cat "$OUT" >&2; fail "delete test count mismatch"; }

echo "=== 5. Flip sole World test (world_sig false -> true -> false) ==="
wf > "$WS/app/src/world_flip_test.pion" <<'EOF'
test "world_probe" (w : World) {
  let _ = w
  if val_1(0) != 4 { panic("world") }
}
EOF
OUT="$TMP_DIR/out5a.txt"
"$PIONC" test app > "$OUT" 2>&1 || { cat "$OUT" >&2; fail "world_sig true failed"; }
grep -q "8 passed; 0 failed" "$OUT" || { cat "$OUT" >&2; fail "world_sig true count mismatch"; }

rm -f "$WS/app/src/world_flip_test.pion"
OUT="$TMP_DIR/out5b.txt"
"$PIONC" test app > "$OUT" 2>&1 || { cat "$OUT" >&2; fail "world_sig false failed"; }
grep -q "7 passed; 0 failed" "$OUT" || { cat "$OUT" >&2; fail "world_sig false count mismatch"; }

echo "=== 6. Production referencing dev_dep must fail (E_DEV_DEPENDENCY_IMPORT / E_TYPE_MISMATCH) ==="
cp "$WS/app/src/m3.pion" "$TMP_DIR/m3.bak"
wf > "$WS/app/src/m3.pion" <<'EOF'
import "devdep"
pub fn val_3(x : Int) -> Int {
  x + devdep::dev_val()
}
EOF
OUT="$TMP_DIR/out6a.txt"
if "$PIONC" test --json app > "$OUT" 2>&1; then
  cat "$OUT" >&2
  fail "prod dev_dep import was not rejected"
fi
grep -q "E_DEV_DEPENDENCY_IMPORT" "$OUT" || { cat "$OUT" >&2; fail "expected E_DEV_DEPENDENCY_IMPORT for prod dev_dep import"; }
wf > "$WS/app/src/m3.pion" <<'EOF'
pub fn val_3(x : Int) -> Int {
  x + devdep::dev_val()
}
EOF
OUT="$TMP_DIR/out6b.txt"
if "$PIONC" test --json app > "$OUT" 2>&1; then
  cat "$OUT" >&2
  fail "prod unqualified dev_dep leak was not rejected"
fi
grep -q "E_TYPE_MISMATCH" "$OUT" || { cat "$OUT" >&2; fail "expected E_TYPE_MISMATCH for prod dev_dep leak"; }
mv "$TMP_DIR/m3.bak" "$WS/app/src/m3.pion"
PION_CAS_TRACE=1 "$PIONC" test app > "$TMP_DIR/out6_ok.txt" 2>&1 || { cat "$TMP_DIR/out6_ok.txt" >&2; fail "restore after dev_dep leak failed"; }

echo "=== 7. test_syms vs extern C conflict must fail with E_DUP_DEF ==="
EX_NAME="boom"
EX_SYM="$(python3 - "$EX_NAME" <<'PY'
import hashlib, sys
h = hashlib.sha256(("pion_test_fn_v1\x00" + sys.argv[1] + "\x000").encode()).hexdigest()[:16]
print(f"pion_test_fn_h{h}")
PY
)"
wf > "$WS/app/src/ext_conflict_test.pion" <<EOF
extern "C" fn ${EX_SYM}() -> Int = "${EX_SYM}"
test "${EX_NAME}" {
  let _ = 1
}
EOF
OUT="$TMP_DIR/out7.txt"
if "$PIONC" test --json app > "$OUT" 2>&1; then
  cat "$OUT" >&2
  fail "extern C conflict was not rejected"
fi
grep -q "E_DUP_DEF" "$OUT" || { cat "$OUT" >&2; fail "expected E_DUP_DEF for extern C conflict"; }
rm -f "$WS/app/src/ext_conflict_test.pion"

echo "=== 8. Corrupt chunk .o and single-package .o both self-heal cleanly ==="
OBJ_SEL="$(python3 - "$CAS/obj" "$TMP_DIR/out1.txt" "$TMP_DIR/out6_ok.txt" <<'PY'
import glob, os, re, sys
obj_dir, out1, out6 = sys.argv[1], sys.argv[2], sys.argv[3]
all_chunk_keys = set()
mans = sorted(glob.glob(os.path.join(obj_dir, "*.objs")))
assert mans, f"no .objs manifest in {obj_dir}"
for m in mans:
  for ln in open(m, encoding="utf-8").read().splitlines()[1:]:
    if ln.strip():
      all_chunk_keys.add(ln.split("\t", 1)[0])
m_ok = re.search(r"okey=([0-9a-f]+)", open(out6, encoding="utf-8").read())
assert m_ok, f"missing active okey in {out6}"
active_mans = [m for m in mans if os.path.basename(m).startswith(m_ok.group(1))]
assert len(active_mans) == 1, f"expected 1 active manifest for okey={m_ok.group(1)}, got {active_mans}"
active_chunk_keys = [
  ln.split("\t", 1)[0]
  for ln in open(active_mans[0], encoding="utf-8").read().splitlines()[1:]
  if ln.strip()
]
chunk_o = ""
for ck in active_chunk_keys:
  p = os.path.join(obj_dir, ck + ".o")
  if os.path.isfile(p) and os.path.getsize(p) >= 64:
    chunk_o = p
    break
m_dep = re.search(r"\[cas\] pkg=dep MISS key=(\S+)", open(out1, encoding="utf-8").read())
assert m_dep, f"missing dep key in {out1}"
dep_prefix = m_dep.group(1)
single_matches = [
  p for p in sorted(glob.glob(os.path.join(obj_dir, dep_prefix + "*.o")))
  if os.path.basename(p)[:-2] not in all_chunk_keys
]
assert len(single_matches) == 1, f"expected 1 dep single-package .o for {dep_prefix}, got {single_matches}"
single_o = single_matches[0]
assert chunk_o and os.path.getsize(chunk_o) >= 64, f"no valid active chunk .o in {obj_dir}"
assert os.path.getsize(single_o) >= 64, f"dep .o not valid: {single_o}"
print(f"{chunk_o}\n{single_o}")
PY
)"
CHUNK_O="$(printf '%s\n' "$OBJ_SEL" | sed -n '1p')"
SINGLE_O="$(printf '%s\n' "$OBJ_SEL" | sed -n '2p')"
[ -n "$CHUNK_O" ] && [ -n "$SINGLE_O" ] || fail "failed to select chunk and single-package .o"
printf 'corrupt' > "$CHUNK_O"
OUT="$TMP_DIR/out8a.txt"
PION_CAS_TRACE=1 "$PIONC" test app > "$OUT" 2>&1 || { cat "$OUT" >&2; fail "corrupt chunk fallback failed"; }
grep -q "7 passed; 0 failed" "$OUT" || { cat "$OUT" >&2; fail "corrupt chunk count mismatch"; }
grep -q "\[cas\] testmeta=app MISS" "$OUT" || { cat "$OUT" >&2; fail "corrupt chunk .o did not trigger testmeta=app MISS"; }
CHUNK_SZ="$(wc -c < "$CHUNK_O" | tr -d ' ')"
[ "$CHUNK_SZ" -ge 64 ] || fail "corrupt chunk .o not healed ($CHUNK_SZ B): $CHUNK_O"

printf 'corrupt' > "$SINGLE_O"
OUT="$TMP_DIR/out8b.txt"
PION_CAS_TRACE=1 "$PIONC" test app > "$OUT" 2>&1 || { cat "$OUT" >&2; fail "corrupt single-package .o fallback failed"; }
grep -q "7 passed; 0 failed" "$OUT" || { cat "$OUT" >&2; fail "corrupt single-package .o count mismatch"; }
grep -q "\[cas\] pkg=dep MISS" "$OUT" || { cat "$OUT" >&2; fail "corrupt single-package .o did not trigger pkg=dep MISS"; }
SINGLE_SZ="$(wc -c < "$SINGLE_O" | tr -d ' ')"
[ "$SINGLE_SZ" -ge 64 ] || fail "corrupt single-package .o not healed ($SINGLE_SZ B): $SINGLE_O"

echo "=== 9. --jobs 1 vs --jobs 4 produce identical test results ==="
rm -rf "$TMP_DIR/cas_j1" "$TMP_DIR/cas_j4"
mkdir -p "$TMP_DIR/cas_j1" "$TMP_DIR/cas_j4"
PION_CACHE_DIR="$TMP_DIR/cas_j1" "$PIONC" test --jobs 1 --json app > "$TMP_DIR/j1.json" 2>&1 || { cat "$TMP_DIR/j1.json" >&2; fail "--jobs 1 failed"; }
PION_CACHE_DIR="$TMP_DIR/cas_j4" "$PIONC" test --jobs 4 --json app > "$TMP_DIR/j4.json" 2>&1 || { cat "$TMP_DIR/j4.json" >&2; fail "--jobs 4 failed"; }
python3 - "$TMP_DIR/j1.json" "$TMP_DIR/j4.json" <<'PY'
import json, sys
j1 = json.loads(open(sys.argv[1]).read())
j4 = json.loads(open(sys.argv[2]).read())
assert j1["ok"] and j4["ok"], (j1, j4)
assert j1["passed"] == j4["passed"] == 7, (j1, j4)
assert j1["failed"] == j4["failed"] == 0, (j1, j4)
print("  --jobs 1 == --jobs 4: 7 passed, 0 failed")
PY

echo "=== 10. CAS index uses bare 64-hex keys (no sig: prefix) and leaves no tgrp temp files ==="
python3 - "$CAS" <<'PY'
import os, re, sys
cas = sys.argv[1]
idx_p = os.path.join(cas, "index.tsv")
assert os.path.isfile(idx_p), f"missing {idx_p}"
lines = open(idx_p).read().splitlines()
bad = [l for l in lines if l.startswith("sig:") or "\tsig:" in l]
assert not bad, f"found forbidden sig: index entries: {bad[:5]}"
keys = {l.split("\t", 1)[0] for l in lines if l and "\t" in l}
sig_keys = [f[:-8] for f in os.listdir(os.path.join(cas, "sig")) if f.endswith(".pionsig")]
assert sig_keys, "expected at least one .pionsig in CAS/sig"
bare_hits = [k for k in sig_keys if re.fullmatch(r"[0-9a-f]{64}", k) and k in keys]
assert bare_hits, f"expected bare 64-hex .pionsig key in index.tsv, sig={sig_keys[:3]} idx_sample={list(keys)[:5]}"
ssa_dir = os.path.join(cas, "ssa")
if os.path.isdir(ssa_dir):
  left = [f for f in os.listdir(ssa_dir) if f.startswith("tgrp")]
  assert not left, f"leftover tgrp temp files in CAS/ssa: {left}"
print(f"  index.tsv bare sig keys hit={len(bare_hits)}, no sig: entries, no tgrp leftovers")
PY

echo "=== 11. Standalone >16-file package on brand-new empty PION_CACHE_DIR (--jobs 1 & 4) ==="
SW="$TMP_DIR/standalone_ws"
mkdir -p "$SW/solo/src"
wf > "$SW/pion.toml" <<'EOF'
[workspace]
members = ["solo"]
EOF
wf > "$SW/solo/pion.toml" <<'EOF'
[package]
name = "solo"
version = "0.1.0"
EOF
si=0
while [ "$si" -lt 18 ]; do
  wf > "$SW/solo/src/s${si}.pion" <<EOF
pub fn sv_${si}(x : Int) -> Int { x + ${si} }
EOF
  si=$((si + 1))
done
wf > "$SW/solo/src/solo_test.pion" <<'EOF'
test "solo_ok" {
  if sv_0(1) + sv_17(0) != 18 { panic("solo") }
}
EOF
for SJ in 1 4; do
  SCAS="$TMP_DIR/solo_cas_${SJ}"
  rm -rf "$SCAS"
  mkdir -p "$SCAS"
  OUT="$TMP_DIR/solo_${SJ}.txt"
  (cd "$SW" && PION_CACHE_DIR="$SCAS" PION_CAS_TRACE=1 "$PIONC" test --jobs "$SJ" solo > "$OUT" 2>&1) || { cat "$OUT" >&2; fail "standalone fresh CAS --jobs ${SJ} failed"; }
  grep -q "1 passed; 0 failed" "$OUT" || { cat "$OUT" >&2; fail "standalone --jobs ${SJ} count mismatch"; }
  grep -q "\[cas\] units=solo made=" "$OUT" || { cat "$OUT" >&2; fail "standalone --jobs ${SJ} did not use grouped units"; }
done

echo "=== 12. Unchanged *_test.pion generic/trait instantiation + prod spawn edit still reports E_NOT_SEND ==="
MW="$TMP_DIR/mut_ws"
MCAS="$TMP_DIR/mut_cas"
mkdir -p "$MW/mpkg/src" "$MCAS"
wf > "$MW/pion.toml" <<'EOF'
[workspace]
members = ["mpkg"]
EOF
wf > "$MW/mpkg/pion.toml" <<'EOF'
[package]
name = "mpkg"
version = "0.1.0"
EOF
mi=0
while [ "$mi" -lt 16 ]; do
  wf > "$MW/mpkg/src/p${mi}.pion" <<EOF
pub fn pv_${mi}(x : Int) -> Int { x + ${mi} }
EOF
  mi=$((mi + 1))
done
wf > "$MW/mpkg/src/core.pion" <<'EOF'
let g_state : Array[Int] = []
pub trait Touch {
  fn touch(self) -> Int
}
pub struct Bad {}
pub struct Good {}
impl Touch for Bad {
  fn touch(self) -> Int {
    g_state.push(1)
    g_state.length()
  }
}
impl Touch for Good {
  fn touch(self) -> Int { 1 }
}
EOF
wf > "$MW/mpkg/src/kick.pion" <<'EOF'
pub fn generic_kick[T : Touch + Send](w : World, x : T) -> Int {
  scope(w, fn(s : Scope) -> Unit {
    spawn(s, fn() -> Unit { let _ = 1 })
  })
  x.touch()
}
EOF
wf > "$MW/mpkg/src/inst_test.pion" <<'EOF'
test "inst_bad_touch" (w : World) {
  if generic_kick(w, Bad::{}) < 1 { panic("bad") }
}
test "inst_good_touch" (w : World) {
  if generic_kick(w, Good::{}) != 1 { panic("good") }
}
EOF
OUT="$TMP_DIR/mut_warm0.txt"
(cd "$MW" && PION_CACHE_DIR="$MCAS" PION_CAS_TRACE=1 "$PIONC" test mpkg > "$OUT" 2>&1) || { cat "$OUT" >&2; fail "mut_ws warm seed failed"; }
grep -q "2 passed; 0 failed" "$OUT" || { cat "$OUT" >&2; fail "mut_ws seed count mismatch"; }
python3 - "$MW/mpkg/src/kick.pion" <<'PY'
import sys
p = sys.argv[1]
open(p, "w").write(
    "pub fn generic_kick[T : Touch + Send](w : World, x : T) -> Int {\n"
    "  scope(w, fn(s : Scope) -> Unit {\n"
    "    spawn(s, fn() -> Unit { let _ = x.touch() })\n"
    "  })\n"
    "  1\n"
    "}\n"
)
PY
OUT="$TMP_DIR/mut_warm1.txt"
if (cd "$MW" && PION_CACHE_DIR="$MCAS" PION_CAS_TRACE=1 "$PIONC" test --json mpkg > "$OUT" 2>&1); then
  cat "$OUT" >&2
  fail "mut_ws warm prod spawn edit bypassed E_NOT_SEND!"
fi
grep -q "E_NOT_SEND" "$OUT" || { cat "$OUT" >&2; fail "mut_ws warm expected E_NOT_SEND"; }
rm -rf "$MCAS"
mkdir -p "$MCAS"
OUT="$TMP_DIR/mut_cold.txt"
if (cd "$MW" && PION_CACHE_DIR="$MCAS" "$PIONC" test --json mpkg > "$OUT" 2>&1); then
  cat "$OUT" >&2
  fail "mut_ws cold prod spawn edit bypassed E_NOT_SEND!"
fi
grep -q "E_NOT_SEND" "$OUT" || { cat "$OUT" >&2; fail "mut_ws cold expected E_NOT_SEND"; }

echo "PASS: test_grouped_incremental"
