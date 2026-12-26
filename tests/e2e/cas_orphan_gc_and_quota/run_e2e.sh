#!/bin/sh
# End-to-end verification for global CAS orphan GC, full bucket indexing, and global LRU quota:
#   1. All CAS write sites are indexed and cleaned cleanly:
#      - Multi-file directory build indexes `usig:*` (the package's unit records), chunk `obj/<key>.o`, and `nativebin:*`
#      - `pionc bench` indexes `benchbin:*`, counted by `cache stats`, removed by `clean`
#      - Single-file Wasm32 build without `-o` indexes `nativebin:<pkg>_<hash>.wasm`
#      - `pionc check --fix` on a multi-package workspace indexes `sig/` entries
#   2. `pionc cache prune --json` sweeps stale unindexed finished-artifact orphan files
#      (`mtime < now - 60s`) across all 9 CAS buckets (including newline-in-filename orphans),
#      while strictly preserving:
#      - fresh unindexed files (`mtime == now`, inside the 60s grace window)
#      - in-progress temp/stage artifacts (`.tmp.`, `.s.<stamp>`, `.ssa.<stamp>`, `.lock`, dotfiles, dirs)
#      - symlinks & external symlink targets (never followed or deleted)
#      - active peer-pinned artifacts (even when unindexed and older than 2 hours)
#   3. Automatic post-run orphan sweep on normal `pionc build` removes `> 10 min` orphans
#      while keeping fresh unindexed files untouched.
#   4. Global LRU quota: 0 evictions under budget (even when binaries > 30%),
#      oldest-first eviction over budget, and same-timestamp binary tie-break
#      before touching older high-reuse `sig/` / `obj/` artifacts, and partial-failed eviction
#      recomputes remaining disk bytes + reports `failed_evictions`.
set -eu

ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)"
PIONC="${1:-$ROOT_DIR/out/pionc}"
if [ ! -x "$PIONC" ]; then
  echo "missing pionc binary: $PIONC" >&2
  exit 1
fi
case "$PIONC" in
  /*) ;;
  *) PIONC="$PWD/$PIONC" ;;
esac

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "=== E2E: cas_orphan_gc_and_quota ==="

# ---------------------------------------------------------------------------
# 1. Verify all write sites index their artifacts (multi-file unit build,
#    pionc bench, single-file wasm32, and check --fix on multi-pkg workspace)
# ---------------------------------------------------------------------------
CAS1="$TMP_DIR/cas1"
mkdir -p "$TMP_DIR/mfile"
cat > "$TMP_DIR/mfile/a.pion" <<'EOF'
fn helper(x : Int) -> Int { x + 41 }
EOF
cat > "$TMP_DIR/mfile/b.pion" <<'EOF'
fn main(w : World) -> Unit {
  io_println(w, helper(1).to_string())
}
EOF

OUT_M="$(PION_CACHE_DIR="$CAS1" "$PIONC" run "$TMP_DIR/mfile")"
[ "$OUT_M" = "42" ] || { echo "FAIL mfile run: $OUT_M" >&2; exit 1; }
python3 -S - "$CAS1" "$ROOT_DIR/tests/e2e" <<'PY'
import os, sys
sys.path.insert(0, sys.argv[2])
sys.dont_write_bytecode = True
import unit_recs
cas = sys.argv[1]
idx = open(os.path.join(cas, "index.tsv")).read().splitlines()
keys = [line.split("\t")[0] for line in idx if line.strip()]
assert any(k.startswith("usig:") for k in keys), f"missing usig: key in {keys}"
assert any(k.startswith("nativebin:") for k in keys), f"missing nativebin: key in {keys}"
# Every .o in obj/ must be indexed!
objs = [f[:-2] for f in os.listdir(os.path.join(cas, "obj")) if f.endswith(".o")]
assert len(objs) >= 2, f"expected >=2 unit .o files, got {objs}"
key_set = set(keys)
for ok in objs:
    assert ok in key_set, f"unindexed unit .o key {ok} not in {keys}"
# ... and the package's records, with one object list per unit (action cache).
recs = [os.path.basename(p)[:-4] for p in unit_recs.rec_files(cas)]
assert len(recs) == 1, f"expected one usig/*.rec, got {recs}"
assert "usig:" + recs[0] in key_set, f"unindexed unit records {recs[0]} not in {keys}"
mans = [n for n in unit_recs.read(cas) if n.endswith(".objs")]
assert len(mans) == 2, f"expected 2 unit object lists, got {mans}"
PY

# Single-file Wasm32 without -o indexes nativebin:*.wasm
cat > "$TMP_DIR/w1.pion" <<'EOF'
fn main(_w : World) -> Unit { () }
EOF
PION_CACHE_DIR="$CAS1" "$PIONC" build --target wasm32 "$TMP_DIR/w1.pion" > /dev/null
python3 -S - "$CAS1" <<'PY'
import os, sys
cas = sys.argv[1]
keys = {line.split("\t")[0] for line in open(os.path.join(cas, "index.tsv")) if line.strip()}
wasms = [f for f in os.listdir(os.path.join(cas, "bin")) if f.endswith(".wasm")]
assert len(wasms) >= 1, "expected cached .wasm in bin/"
for wf in wasms:
    assert f"nativebin:{wf}" in keys, f"unindexed single-file wasm {wf}"
PY

# pionc bench indexes benchbin:* and `pionc clean` clears benchbin/
CAS_BENCH="$TMP_DIR/cas_bench"
cat > "$TMP_DIR/b.pion" <<'EOF'
bench "add_one" {
  let mut s = 0
  let mut i = 0
  while i < 10 {
    s = s + i
    i = i + 1
  }
  let _ = s
}
EOF
PION_CACHE_DIR="$CAS_BENCH" "$PIONC" bench --json --iters 1 --samples 1 "$TMP_DIR/b.pion" > /dev/null
STATS_B1="$(PION_CACHE_DIR="$CAS_BENCH" "$PIONC" cache stats --json)"
PION_CACHE_DIR="$CAS_BENCH" "$PIONC" clean --json > /dev/null
STATS_B2="$(PION_CACHE_DIR="$CAS_BENCH" "$PIONC" cache stats --json)"
python3 -S - "$CAS_BENCH" "$STATS_B1" "$STATS_B2" <<'PY'
import json, os, sys
cas, s1_raw, s2_raw = sys.argv[1], sys.argv[2], sys.argv[3]
s1, s2 = json.loads(s1_raw), json.loads(s2_raw)
assert s1["bin"]["files"] >= 1, f"benchbin not counted in stats: {s1}"
assert s2["total_files"] == 0, f"clean left files behind: {s2}"
bb = os.path.join(cas, "benchbin")
if os.path.isdir(bb):
    assert os.listdir(bb) == [], f"clean left benchbin files: {os.listdir(bb)}"
PY

# Multi-pkg workspace `pionc check --fix` indexes sig/ entries
CAS_LINT="$TMP_DIR/cas_lint"
mkdir -p "$TMP_DIR/lws/dep/src" "$TMP_DIR/lws/app/src"
cat > "$TMP_DIR/lws/pion.toml" <<'EOF'
[workspace]
members = ["dep", "app"]
EOF
cat > "$TMP_DIR/lws/dep/pion.toml" <<'EOF'
[package]
name = "dep"
version = "0.1.0"
EOF
cat > "$TMP_DIR/lws/dep/src/lib.pion" <<'EOF'
pub fn answer() -> Int { 7 }
EOF
cat > "$TMP_DIR/lws/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"
[dependencies]
dep = { path = "../dep" }
EOF
cat > "$TMP_DIR/lws/app/src/main.pion" <<'EOF'
import "dep"
fn main(w : World) -> Unit {
  io_println(w, dep::answer().to_string())
}
EOF
PION_CACHE_DIR="$CAS_LINT" "$PIONC" check --fix "$TMP_DIR/lws/app" > /dev/null
python3 -S - "$CAS_LINT" <<'PY'
import os, sys
cas = sys.argv[1]
idx_p = os.path.join(cas, "index.tsv")
assert os.path.isfile(idx_p), "lint did not create index.tsv"
keys = {line.split("\t")[0] for line in open(idx_p) if line.strip()}
sigs = [f[:-8] for f in os.listdir(os.path.join(cas, "sig")) if f.endswith(".pionsig")]
assert len(sigs) >= 1, "expected dep .pionsig"
for sk in sigs:
    assert sk in keys, f"unindexed lint sig key {sk} not in {keys}"
PY
echo "(1) all CAS write sites indexed (usig, unit obj, wasm bin, benchbin, lint sig) -> OK"

# ---------------------------------------------------------------------------
# 2. `pionc cache prune --json` orphan sweep + grace window + symlink safety
#    + active peer pin protection
# ---------------------------------------------------------------------------
CAS2="$TMP_DIR/cas2"
OUTSIDE_TARGET="$TMP_DIR/outside_secret.txt"
printf 'keep-me\n' > "$OUTSIDE_TARGET"

# Seed a valid build first so index.tsv exists
PION_CACHE_DIR="$CAS2" "$PIONC" build "$TMP_DIR/mfile" -o "$TMP_DIR/mfile_bin" > /dev/null

python3 -S - "$CAS2" "$OUTSIDE_TARGET" "$PIONC" <<'PY'
import fcntl, json, os, subprocess, sys, time

cas, outside, pionc = sys.argv[1], sys.argv[2], sys.argv[3]
now = time.time()
old_t = now - 7200  # 2 hours ago

stale_orphans = [
    ("sig", "deadbeef01.pionsig"),
    ("ssa", "deadbeef02.ssa"),
    ("obj", "deadbeef03.o"),
    ("obj", "deadbeef03.objs"),
    ("bin", "orphan_0123456789abcdef"),
    ("testbin", "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"),
    ("testmeta", "orphan_tm_06.tsv"),
    ("usig", "deadbeef07.sig"),
    ("rt", "pion_rt_prof_orphan08.a"),
    ("benchbin", "orphan_fedcba9876543210"),
    ("bin", "orphan_nl\nline_0123456789abcdef"),
]
for b, name in stale_orphans:
    d = os.path.join(cas, b)
    os.makedirs(d, exist_ok=True)
    p = os.path.join(d, name)
    with open(p, "wb") as f:
        f.write(b"X" * 2048)
    os.utime(p, (old_t, old_t))

# Non-allowlisted in-progress temp/stage files, unknown user files & directories aged >2h: MUST NEVER be swept!
protected_non_allowlisted = [
    os.path.join(cas, "obj", "active_compile.o.tmp.99999.1"),
    os.path.join(cas, "obj", "active_asm.s.99999.1"),
    os.path.join(cas, "ssa", "active_ssa.ssa.99999.1"),
    os.path.join(cas, "obj", ".hidden_dotfile.o"),
    os.path.join(cas, "obj", "some_key.lock"),
    os.path.join(cas, "testmeta", "metadata.json"),
    os.path.join(cas, "bin", "user_notes.txt"),
    os.path.join(cas, "bin", "app_0123456789abcdef.wasm.exe"),
    os.path.join(cas, "testbin", "README.md"),
    os.path.join(cas, "testbin", "1234567890abcdef.wasm.exe"),
    os.path.join(cas, "benchbin", "custom.bin"),
    os.path.join(cas, "benchbin", "app_0123456789abcdef.o.wasm"),
]
for pf in protected_non_allowlisted:
    os.makedirs(os.path.dirname(pf), exist_ok=True)
    with open(pf, "wb") as f:
        f.write(b"T" * 512)
    os.utime(pf, (old_t, old_t))

protected_dirs = [
    os.path.join(cas, "obj", "cstub_stage_99999"),
    os.path.join(cas, "bin", ".pion_ld.99999.1"),
]
for sd in protected_dirs:
    os.makedirs(sd, exist_ok=True)
    inner = os.path.join(sd, "compiling.o")
    with open(inner, "wb") as f:
        f.write(b"L" * 1024)
    os.utime(inner, (old_t, old_t))
    os.utime(sd, (old_t, old_t))

# External directory symlinked into `rt/` and `benchbin/`: `cache stats` MUST NOT follow!
ext_dir = os.path.join(os.path.dirname(outside), "ext_big_dir")
os.makedirs(ext_dir, exist_ok=True)
with open(os.path.join(ext_dir, "big.bin"), "wb") as f:
    f.write(b"E" * 1048576)
os.makedirs(os.path.join(cas, "rt"), exist_ok=True)
os.makedirs(os.path.join(cas, "benchbin"), exist_ok=True)
os.symlink(ext_dir, os.path.join(cas, "rt", "linked_ext"))
os.symlink(ext_dir, os.path.join(cas, "benchbin", "linked_ext"))

# Fresh unindexed file (mtime == now): MUST survive the 60s grace window
fresh_p = os.path.join(cas, "obj", "fresh_inflight_00.o")
with open(fresh_p, "wb") as f:
    f.write(b"F" * 1024)

# Symlink to outside file with old mtime: MUST NOT be followed or delete target
sym_p = os.path.join(cas, "obj", "evil_symlink.o")
os.symlink(outside, sym_p)

# Active peer-pinned file (even though unindexed and 2 hours old!): MUST survive!
peer_key = "peerpin_live_abc123"
peer_obj = os.path.join(cas, "obj", peer_key + ".o")
with open(peer_obj, "wb") as f:
    f.write(b"P" * 1024)
os.utime(peer_obj, (old_t, old_t))

pins_dir = os.path.join(cas, "pins")
os.makedirs(pins_dir, exist_ok=True)
pin_lock_p = os.path.join(pins_dir, "test_peer.pin.lock")
pin_data_p = os.path.join(pins_dir, "test_peer.pin")
with open(pin_data_p, "w") as f:
    f.write(peer_key + "\n")
lk_fd = os.open(pin_lock_p, os.O_CREAT | os.O_RDWR, 0o600)
fcntl.flock(lk_fd, fcntl.LOCK_EX)
try:
    env = os.environ.copy()
    env["PION_CACHE_DIR"] = cas
    res = subprocess.run([pionc, "cache", "prune", "--json"], env=env, capture_output=True, text=True, check=True)
    info = json.loads(res.stdout)
    assert info["ok"] is True, info
    # Every stale artifact a key owns is adopted into the index (it leaves only through
    # LRU eviction); only the name no key owns (a newline in it) is swept.
    assert info["orphans_removed"] == 1 and info["orphan_bytes_removed"] == 2048, f"expected exactly the unowned orphan removed, got {info}"
    assert info["failed_evictions"] == 0, info
    idx_keys = {line.split("\t")[0] for line in open(os.path.join(cas, "index.tsv")) if line.strip()}
    for b, name in stale_orphans:
        if "\n" in name:
            assert not os.path.exists(os.path.join(cas, b, name)), f"unowned orphan survived: {b}/{name!r}"
        else:
            assert os.path.isfile(os.path.join(cas, b, name)), f"adoptable artifact was swept: {b}/{name!r}"
    for k in ("deadbeef01", "deadbeef02", "deadbeef03", "nativebin:orphan_0123456789abcdef", "testmeta:orphan_tm_06.tsv", "usig:deadbeef07", "pion_rt_prof_orphan08", "benchbin:orphan_fedcba9876543210"):
        assert k in idx_keys, f"stale artifact not adopted as {k}: {sorted(idx_keys)}"
    for pf in protected_non_allowlisted:
        assert os.path.isfile(pf), f"non-allowlisted in-progress file was swept: {pf}"
    for sd in protected_dirs:
        assert os.path.isdir(sd) and os.path.isfile(os.path.join(sd, "compiling.o")), f"directory was swept: {sd}"
    assert os.path.isfile(fresh_p), "fresh unindexed file was prematurely swept!"
    assert os.path.islink(sym_p), "symlink should not be removed by regular-file sweep"
    assert os.path.isfile(outside) and open(outside).read() == "keep-me\n", "outside symlink target modified!"
    assert os.path.isfile(peer_obj), "active peer-pinned artifact was swept!"
    # Verify `cache stats` does NOT follow symlinks in `rt/` or `benchbin/`
    st_res = subprocess.run([pionc, "cache", "stats", "--json"], env=env, capture_output=True, text=True, check=True)
    st_info = json.loads(st_res.stdout)
    assert st_info["bin"]["bytes"] < 524288 and st_info["obj"]["bytes"] < 524288, f"cache stats followed symlinked ext_dir: {st_info}"
finally:
    fcntl.flock(lk_fd, fcntl.LOCK_UN)
    os.close(lk_fd)

# Verify `cache stats` & `doctor` do NOT follow a bucket directory itself being a symlink!
cas_bsym = cas + "_bucket_sym"
os.makedirs(cas_bsym, exist_ok=True)
os.symlink(ext_dir, os.path.join(cas_bsym, "benchbin"))
env_bs = os.environ.copy()
env_bs["PION_CACHE_DIR"] = cas_bsym
st_bs = json.loads(subprocess.run([pionc, "cache", "stats", "--json"], env=env_bs, capture_output=True, text=True, check=True).stdout)
assert st_bs["bin"]["files"] == 0 and st_bs["bin"]["bytes"] == 0, f"cache stats followed symlinked benchbin bucket: {st_bs}"
PY
echo "(2) cache prune orphan sweep + grace window + symlink safety + peer pin -> OK"

# ---------------------------------------------------------------------------
# 3. Automatic post-run orphan sweep on normal `pionc build`
# ---------------------------------------------------------------------------
CAS3="$TMP_DIR/cas3"
mkdir -p "$CAS3/obj"
python3 -S - "$CAS3" <<'PY'
import os, sys, time
cas = sys.argv[1]
old_t = time.time() - 7200
empty_p = os.path.join(cas, "obj", "auto_empty_orphan.o")
open(empty_p, "wb").close()
os.utime(empty_p, (old_t, old_t))
old_p = os.path.join(cas, "obj", "auto_stale_orphan.o")
with open(old_p, "wb") as f:
    f.write(b"A" * 4096)
os.utime(old_p, (old_t, old_t))
fresh_p = os.path.join(cas, "obj", "auto_fresh_orphan.o")
with open(fresh_p, "wb") as f:
    f.write(b"B" * 4096)
PY
PION_CACHE_DIR="$CAS3" "$PIONC" build "$TMP_DIR/mfile" -o "$TMP_DIR/mfile_bin3" > /dev/null
[ ! -e "$CAS3/obj/auto_empty_orphan.o" ] || { echo "FAIL: auto post-run sweep missed a stale empty orphan" >&2; exit 1; }
[ -f "$CAS3/obj/auto_stale_orphan.o" ] || { echo "FAIL: auto post-run sweep deleted an adoptable artifact" >&2; exit 1; }
grep -q '^auto_stale_orphan	' "$CAS3/index.tsv" || { echo "FAIL: auto post-run sweep did not adopt auto_stale_orphan" >&2; exit 1; }
[ -f "$CAS3/obj/auto_fresh_orphan.o" ] || { echo "FAIL: auto post-run sweep deleted fresh file" >&2; exit 1; }
echo "(3) automatic post-run sweep adopts named artifacts, removes stale unowned ones -> OK"

# ---------------------------------------------------------------------------
# 4. Global LRU quota: 0 evictions under budget, oldest-first over budget,
#    same-timestamp binary tie-break
# ---------------------------------------------------------------------------
CAS4="$TMP_DIR/cas4"
mkdir -p "$CAS4/obj" "$CAS4/bin"
python3 -S - "$CAS4" "$PIONC" <<'PY'
import json, os, subprocess, sys
cas, pionc = sys.argv[1], sys.argv[2]
# (4a) Under budget: Total = 70 KB <= 100 KB max, bin = 40 KB (> 30%).
# Must evict 0 entries.
obj_p = os.path.join(cas, "obj", "reusable_obj_1.o")
bin1_p = os.path.join(cas, "bin", "old_bin_1")
bin2_p = os.path.join(cas, "bin", "new_bin_2")
for p, sz in [(obj_p, 30 * 1024), (bin1_p, 20 * 1024), (bin2_p, 20 * 1024)]:
    with open(p, "wb") as f:
        f.write(b"Z" * sz)
with open(os.path.join(cas, "index.tsv"), "w") as f:
    f.write(f"reusable_obj_1\t{30*1024}\t100\n")
    f.write(f"nativebin:old_bin_1\t{20*1024}\t200\n")
    f.write(f"nativebin:new_bin_2\t{20*1024}\t300\n")
env = os.environ.copy()
env["PION_CACHE_DIR"] = cas
env["PION_CACHE_MAX_KB"] = "100"
res = subprocess.run([pionc, "cache", "prune", "--json"], env=env, capture_output=True, text=True, check=True)
info = json.loads(res.stdout)
assert info["ok"] is True and info["evicted"] == 0 and info["failed_evictions"] == 0, f"expected 0 evicted under budget, got {info}"
assert os.path.isfile(obj_p) and os.path.isfile(bin1_p) and os.path.isfile(bin2_p), "under-budget prune removed entries!"

# (4b) Over budget (Total = 110 KB > 100 KB, watermark = 80 KB): older obj (ts=100)
# must be evicted before newer binaries (ts=200, ts=300).
obj_old2 = os.path.join(cas, "obj", "reusable_obj_2.o")
with open(obj_old2, "wb") as f:
    f.write(b"Z" * (40 * 1024))
with open(os.path.join(cas, "index.tsv"), "w") as f:
    f.write(f"reusable_obj_1\t{30*1024}\t100\n")
    f.write(f"reusable_obj_2\t{40*1024}\t150\n")
    f.write(f"nativebin:old_bin_1\t{20*1024}\t200\n")
    f.write(f"nativebin:new_bin_2\t{20*1024}\t300\n")
res2 = subprocess.run([pionc, "cache", "prune", "--json"], env=env, capture_output=True, text=True, check=True)
info2 = json.loads(res2.stdout)
assert info2["ok"] is True and info2["evicted"] == 1 and info2["failed_evictions"] == 0, f"expected 1 old obj evicted, got {info2}"
assert not os.path.exists(obj_p), "oldest obj was not evicted first under global LRU!"
assert os.path.isfile(obj_old2) and os.path.isfile(bin1_p) and os.path.isfile(bin2_p), "newer entries should survive!"

# (4c) Over budget with same-timestamp tie (all ts=500, Total = 110 KB > 100 KB):
# final-linked binary must be evicted before reusable obj.
with open(obj_p, "wb") as f:
    f.write(b"Z" * (30 * 1024))
with open(os.path.join(cas, "index.tsv"), "w") as f:
    f.write(f"reusable_obj_1\t{30*1024}\t500\n")
    f.write(f"reusable_obj_2\t{40*1024}\t500\n")
    f.write(f"nativebin:old_bin_1\t{20*1024}\t500\n")
    f.write(f"nativebin:new_bin_2\t{20*1024}\t500\n")
res3 = subprocess.run([pionc, "cache", "prune", "--json"], env=env, capture_output=True, text=True, check=True)
info3 = json.loads(res3.stdout)
assert info3["ok"] is True and info3["evicted"] == 2 and info3["failed_evictions"] == 0, f"expected 2 tied binaries evicted, got {info3}"
assert os.path.isfile(obj_p) and os.path.isfile(obj_old2), "reusable objs evicted before tied binaries!"
assert not os.path.exists(bin1_p) and not os.path.exists(bin2_p), "tied binaries not evicted first!"
PY

# Partial-failed eviction: when sig+ssa unlink succeeds but obj unlink fails,
# index.tsv retains the key with recomputed remaining disk bytes and reports failed_evictions=1.
CAS4_PART="$TMP_DIR/cas4_partial"
mkdir -p "$CAS4_PART/sig" "$CAS4_PART/ssa" "$CAS4_PART/obj"
python3 -S - "$CAS4_PART" "$PIONC" <<'PY'
import json, os, subprocess, sys
cas, pionc = sys.argv[1], sys.argv[2]
k = "partial_evict_key"
sig_p = os.path.join(cas, "sig", k + ".pionsig")
ssa_p = os.path.join(cas, "ssa", k + ".ssa")
obj_p = os.path.join(cas, "obj", k + ".o")
with open(sig_p, "wb") as f:
    f.write(b"S" * 2048)
with open(ssa_p, "wb") as f:
    f.write(b"A" * 4096)
is_root = hasattr(os, "geteuid") and os.geteuid() == 0
if not is_root:
    with open(obj_p, "wb") as f:
        f.write(b"O" * 8192)
    expected_rem = 8192
    os.chmod(os.path.join(cas, "obj"), 0o555)
else:
    os.makedirs(obj_p, exist_ok=True)
    expected_rem = 0
with open(os.path.join(cas, "index.tsv"), "w") as f:
    f.write(f"{k}\t14336\t100\n")
try:
    env = os.environ.copy()
    env["PION_CACHE_DIR"] = cas
    env["PION_CACHE_MAX_KB"] = "1"
    res = subprocess.run([pionc, "cache", "prune", "--json"], env=env, capture_output=True, text=True, check=True)
    info = json.loads(res.stdout)
    assert info["ok"] is True, info
    assert info["evicted"] == 0, info
    assert info["failed_evictions"] == 1, f"expected failed_evictions=1, got {info}"
    assert info["after_bytes"] == expected_rem, f"expected after_bytes={expected_rem} (recomputed), got {info}"
    assert not os.path.exists(sig_p) and not os.path.exists(ssa_p), "sig/ssa should have been unlinked"
    rows = [line.split("\t") for line in open(os.path.join(cas, "index.tsv")) if line.strip()]
    assert len(rows) == 1 and rows[0][0] == k and int(rows[0][1]) == expected_rem, f"bad retained row: {rows}"
finally:
    if not is_root:
        os.chmod(os.path.join(cas, "obj"), 0o755)
PY

# Failed-eviction skip: when the oldest entry (800 B) cannot be removed, prune must
# skip it and evict the newer removable entry (600 B) to get under the 1,024 B quota!
CAS4_SKIP="$TMP_DIR/cas4_skip"
mkdir -p "$CAS4_SKIP/sig" "$CAS4_SKIP/obj"
python3 -S - "$CAS4_SKIP" "$PIONC" <<'PY'
import json, os, subprocess, sys
cas, pionc = sys.argv[1], sys.argv[2]
is_root = hasattr(os, "geteuid") and os.geteuid() == 0
k_old = "stuck_old_entry"
k_new = "removable_new_entry"
old_p = os.path.join(cas, "sig", k_old + ".pionsig")
new_p = os.path.join(cas, "obj", k_new + ".o")
with open(new_p, "wb") as f:
    f.write(b"N" * 600)
if not is_root:
    with open(old_p, "wb") as f:
        f.write(b"O" * 800)
    expected_evicted = 1
    expected_after = 800
    os.chmod(os.path.join(cas, "sig"), 0o555)
else:
    os.makedirs(old_p, exist_ok=True)
    expected_evicted = 0
    expected_after = 600
with open(os.path.join(cas, "index.tsv"), "w") as f:
    f.write(f"{k_old}\t800\t100\n")
    f.write(f"{k_new}\t600\t200\n")
try:
    env = os.environ.copy()
    env["PION_CACHE_DIR"] = cas
    env["PION_CACHE_MAX_KB"] = "1"
    res = subprocess.run([pionc, "cache", "prune", "--json"], env=env, capture_output=True, text=True, check=True)
    info = json.loads(res.stdout)
    assert info["ok"] is True, info
    assert info["failed_evictions"] == 1, f"expected failed_evictions=1, got {info}"
    assert info["evicted"] == expected_evicted, f"expected evicted={expected_evicted}, got {info}"
    assert info["after_bytes"] == expected_after, f"expected after_bytes={expected_after}, got {info}"
    if not is_root:
        assert not os.path.exists(new_p), "newer removable entry was not evicted!"
    else:
        assert os.path.exists(new_p), "under root dir-recompute (600 <= 1024), newer entry should stay!"
finally:
    if not is_root:
        os.chmod(os.path.join(cas, "sig"), 0o755)
PY

# Failed-eviction retry watermark: budget 100 KiB (80% watermark = 81,920 B),
# total 110 KiB = 10 KiB stuck (read-only sig/) + 25 KiB + 75 KiB removable.
# Round 0 fails on 10 KiB and removes 25 KiB (leaving 85 KiB <= 100 KiB);
# Round 1 MUST continue evicting to <= 80% watermark (removing 75 KiB, leaving 10 KiB).
CAS4_WM="$TMP_DIR/cas4_wm"
mkdir -p "$CAS4_WM/sig" "$CAS4_WM/obj"
python3 -S - "$CAS4_WM" "$PIONC" <<'PY'
import json, os, subprocess, sys
cas, pionc = sys.argv[1], sys.argv[2]
is_root = hasattr(os, "geteuid") and os.geteuid() == 0
if not is_root:
    stuck_p = os.path.join(cas, "sig", "stuck_10k.pionsig")
    p25 = os.path.join(cas, "obj", "evict_25k.o")
    p75 = os.path.join(cas, "obj", "evict_75k.o")
    with open(stuck_p, "wb") as f:
        f.write(b"S" * 10240)
    with open(p25, "wb") as f:
        f.write(b"A" * 25600)
    with open(p75, "wb") as f:
        f.write(b"B" * 76800)
    with open(os.path.join(cas, "index.tsv"), "w") as f:
        f.write("stuck_10k\t10240\t100\n")
        f.write("evict_25k\t25600\t200\n")
        f.write("evict_75k\t76800\t300\n")
    os.chmod(os.path.join(cas, "sig"), 0o555)
    try:
        env = os.environ.copy()
        env["PION_CACHE_DIR"] = cas
        env["PION_CACHE_MAX_KB"] = "100"
        res = subprocess.run([pionc, "cache", "prune", "--json"], env=env, capture_output=True, text=True, check=True)
        info = json.loads(res.stdout)
        assert info["ok"] is True, info
        assert info["failed_evictions"] == 1, f"expected failed_evictions=1, got {info}"
        assert info["evicted"] == 2, f"expected retry to evict both removable entries (2), got {info}"
        assert info["after_bytes"] <= 81920 and info["after_bytes"] == 10240, f"expected after_bytes==10240 (<=80% watermark 81920), got {info}"
        assert not os.path.exists(p25) and not os.path.exists(p75), "removable entries should both be evicted"
    finally:
        os.chmod(os.path.join(cas, "sig"), 0o755)
PY

# Symlinked bucket itself: failed eviction recomputation MUST NOT count external target bytes into quota!
CAS4_BSYM="$TMP_DIR/cas4_bsym"
EXT_BSYM="$TMP_DIR/ext_bsym_dir"
mkdir -p "$CAS4_BSYM" "$EXT_BSYM"
python3 -S - "$CAS4_BSYM" "$EXT_BSYM" "$PIONC" <<'PY'
import json, os, subprocess, sys
cas, ext, pionc = sys.argv[1], sys.argv[2], sys.argv[3]
target = os.path.join(ext, "app_0123456789abcdef")
with open(target, "wb") as f:
    f.write(b"Z" * 1048576)
os.symlink(ext, os.path.join(cas, "bin"))
with open(os.path.join(cas, "index.tsv"), "w") as f:
    f.write("nativebin:app_0123456789abcdef\t2048\t100\n")
env = os.environ.copy()
env["PION_CACHE_DIR"] = cas
env["PION_CACHE_MAX_KB"] = "1"
res = subprocess.run([pionc, "cache", "prune", "--json"], env=env, capture_output=True, text=True, check=True)
info = json.loads(res.stdout)
assert info["ok"] is True, info
assert info["failed_evictions"] == 1, f"expected failed_evictions=1 for symlinked bin bucket, got {info}"
assert info["after_bytes"] == 0, f"symlinked bucket target bytes leaked into after_bytes: {info}"
assert os.path.getsize(target) == 1048576, "external symlinked target was modified!"
PY
echo "(4) Global LRU quota (under-budget 0 eviction, oldest-first, same-ts binary tie-break) + partial-failed-eviction recomputation + skip-failed retry -> OK"

# ---------------------------------------------------------------------------
# 5. Concurrent bench vs aggressive `cache prune`, warm HIT index self-healing,
#    0-byte usig HIT, spaces in Wasm filename + auto sweep, and `--emit-ssa` bytes
# ---------------------------------------------------------------------------
CAS5="$TMP_DIR/cas5"
mkdir -p "$TMP_DIR/mfile_empty"
cat > "$TMP_DIR/mfile_empty/a_comment_only.pion" <<'EOF'
// comment-only unit produces a valid 0-byte .sig
EOF
cat > "$TMP_DIR/mfile_empty/b_main.pion" <<'EOF'
fn main(w : World) -> Unit {
  io_println(w, "ok_empty_usig")
}
EOF
OUT_E1="$(PION_CACHE_DIR="$CAS5" "$PIONC" run "$TMP_DIR/mfile_empty")"
[ "$OUT_E1" = "ok_empty_usig" ] || { echo "FAIL mfile_empty run1: $OUT_E1" >&2; exit 1; }
# Simulate index.tsv loss and verify warm HIT heals index.tsv (including 0-byte usig!)
rm -f "$CAS5/index.tsv"
OUT_E2="$(PION_CACHE_DIR="$CAS5" "$PIONC" run "$TMP_DIR/mfile_empty")"
[ "$OUT_E2" = "ok_empty_usig" ] || { echo "FAIL mfile_empty run2: $OUT_E2" >&2; exit 1; }
python3 -S - "$CAS5" "$ROOT_DIR/tests/e2e" <<'PY'
import os, sys
sys.path.insert(0, sys.argv[2])
sys.dont_write_bytecode = True
import unit_recs
cas = sys.argv[1]
idx_p = os.path.join(cas, "index.tsv")
assert os.path.isfile(idx_p), "warm HIT did not heal missing index.tsv!"
keys = [line.split("\t")[0] for line in open(idx_p) if line.strip()]
assert any(k.startswith("usig:") for k in keys), f"missing healed usig: in {keys}"
assert any(k.startswith("nativebin:") for k in keys), f"missing healed nativebin: in {keys}"
sigs = [body for name, body in unit_recs.read(cas).items() if name.endswith(".sig")]
assert b"" in sigs, "expected a 0-byte .sig record"
PY

# Space in single-file Wasm AND native `run` filename + automatic orphan sweep + `-o .lock`
CAS_WSPACE="$TMP_DIR/cas_wspace"
mkdir -p "$CAS_WSPACE/obj"
cat > "$TMP_DIR/hello world.pion" <<'EOF'
fn main(w : World) -> Unit { io_println(w, "ok_space") }
EOF
python3 -S - "$CAS_WSPACE" <<'PY'
import os, sys, time
cas = sys.argv[1]
p = os.path.join(cas, "obj", "wspace_stale.o")
with open(p, "wb") as f:
    f.write(b"W" * 4096)
old_t = time.time() - 7200
os.utime(p, (old_t, old_t))
PY
PION_CACHE_DIR="$CAS_WSPACE" "$PIONC" build --target wasm32 "$TMP_DIR/hello world.pion" > /dev/null
OUT_SPACE="$(PION_CACHE_DIR="$CAS_WSPACE" "$PIONC" run "$TMP_DIR/hello world.pion")"
[ "$OUT_SPACE" = "ok_space" ] || { echo "FAIL hello world run: $OUT_SPACE" >&2; exit 1; }
# Verify `-o .lock` never collides with sibling stage owner lock (POSIX & Windows).
mkdir -p "$TMP_DIR/dotlock_out"
PION_CACHE_DIR="$CAS_WSPACE" "$PIONC" build --target wasm32 "$TMP_DIR/hello world.pion" -o "$TMP_DIR/dotlock_out/.lock" > /dev/null
[ -s "$TMP_DIR/dotlock_out/.lock" ] || { echo "FAIL: -o .lock output missing" >&2; exit 1; }
python3 -S - "$CAS_WSPACE" <<'PY'
import os, sys
cas = sys.argv[1]
assert os.path.isfile(os.path.join(cas, "index.tsv")), "space-filename build skipped index.tsv!"
keys = [line.split("\t")[0] for line in open(os.path.join(cas, "index.tsv")) if line.strip()]
assert any(k.startswith("nativebin:") and k.endswith(".wasm") for k in keys), f"missing wasm key: {keys}"
assert any(k.startswith("nativebin:") and not k.endswith(".wasm") for k in keys), f"missing native space-filename key: {keys}"
assert "wspace_stale" in keys and os.path.isfile(os.path.join(cas, "obj", "wspace_stale.o")), "single-file wasm did not trigger the auto sweep (which adopts wspace_stale.o)!"
PY

# Symlinked `PION_CACHE_DIR` root MUST allow quota eviction & orphan sweep on disk!
CAS_REAL="$TMP_DIR/cas_symlink_real"
CAS_LINK="$TMP_DIR/cas_symlink_link"
mkdir -p "$CAS_REAL"
ln -s "$CAS_REAL" "$CAS_LINK"
PION_CACHE_DIR="$CAS_LINK" "$PIONC" build --target wasm32 "$TMP_DIR/w1.pion" > /dev/null
cat > "$TMP_DIR/w2.pion" <<'EOF'
fn main(_w : World) -> Unit { let _ = 2 }
EOF
PION_CACHE_DIR="$CAS_LINK" "$PIONC" build --target wasm32 "$TMP_DIR/w2.pion" > /dev/null
python3 -S - "$CAS_LINK" "$CAS_REAL" "$PIONC" <<'PY'
import json, os, subprocess, sys
cas_link, cas_real, pionc = sys.argv[1], sys.argv[2], sys.argv[3]
bin_dir = os.path.join(cas_real, "bin")
before_files = [f for f in os.listdir(bin_dir) if f.endswith(".wasm")]
assert len(before_files) >= 2, f"expected >=2 wasm files before prune, got {before_files}"
env = os.environ.copy()
env["PION_CACHE_DIR"] = cas_link
env["PION_CACHE_MAX_KB"] = "1"
res = subprocess.run([pionc, "cache", "prune", "--json"], env=env, capture_output=True, text=True, check=True)
info = json.loads(res.stdout)
assert info["ok"] is True and info["evicted"] >= 2 and info["after_bytes"] == 0, info
after_files = [f for f in os.listdir(bin_dir) if f.endswith(".wasm")]
assert len(after_files) == 0, f"symlink PION_CACHE_DIR prune left files on disk: {after_files}"
PY

# `--emit-ssa` index bytes include both `.ssa` and `.pionsig`, and warm HIT heals index + leaves 0 `.pin.lock`
CAS_SSA="$TMP_DIR/cas_ssa"
PION_CACHE_DIR="$CAS_SSA" "$PIONC" build "$TMP_DIR/w1.pion" --emit-ssa "$TMP_DIR/w1_out.ssa" > /dev/null
python3 -S - "$CAS_SSA" <<'PY'
import os, sys
cas = sys.argv[1]
rows = [line.split("\t") for line in open(os.path.join(cas, "index.tsv")) if line.strip()]
assert len(rows) == 1, f"expected 1 row in cas_ssa, got {rows}"
key, sz_s = rows[0][0], int(rows[0][1])
ssa_sz = os.path.getsize(os.path.join(cas, "ssa", key + ".ssa"))
sig_sz = os.path.getsize(os.path.join(cas, "sig", key + ".pionsig"))
assert sz_s == ssa_sz + sig_sz, f"emit-ssa byte mismatch: indexed={sz_s} vs ssa({ssa_sz})+sig({sig_sz})"
PY
rm -f "$CAS_SSA/index.tsv"
PION_CACHE_DIR="$CAS_SSA" "$PIONC" build "$TMP_DIR/w1.pion" --emit-ssa "$TMP_DIR/w1_out2.ssa" > /dev/null
PION_CACHE_DIR="$CAS_SSA" "$PIONC" build "$TMP_DIR/w1.pion" --emit-ssa "$TMP_DIR/w1_out3.ssa" > /dev/null
python3 -S - "$CAS_SSA" <<'PY'
import os, sys
cas = sys.argv[1]
assert os.path.isfile(os.path.join(cas, "index.tsv")), "warm --emit-ssa did not heal index.tsv!"
rows = [line.split("\t") for line in open(os.path.join(cas, "index.tsv")) if line.strip()]
assert len(rows) == 1, f"expected 1 healed row in cas_ssa, got {rows}"
pins_dir = os.path.join(cas, "pins")
leftover = [f for f in os.listdir(pins_dir) if f.endswith(".pin.lock")] if os.path.isdir(pins_dir) else []
assert len(leftover) == 0, f"warm --emit-ssa leaked .pin.lock files: {leftover}"
PY

# Synchronized concurrent bench vs aggressive `cache prune` (with valid index.tsv!),
# plus separate bench warm-HIT self-healing check.
CAS_BCONC="$TMP_DIR/cas_bconc"
BENCH_READY="$TMP_DIR/bench_ready.flag"
PRUNE_DONE="$TMP_DIR/prune_done.flag"
BENCH_SAW_DONE="$TMP_DIR/bench_saw_done.flag"
cat > "$TMP_DIR/b_slow.pion" <<EOF
extern "C" fn fopen(path : Ptr, mode : Ptr) -> Ptr
extern "C" fn fclose(fp : Ptr) -> Int

bench "sync_spin" {
  let rf = unsafe { fopen("$BENCH_READY".as_cstr(), "r".as_cstr()) }
  if ptr_is_null(rf) {
    let wf = unsafe { fopen("$BENCH_READY".as_cstr(), "w".as_cstr()) }
    if !ptr_is_null(wf) {
      let _ = unsafe { fclose(wf) }
    }
    let mut saw = false
    let mut tries = 0
    while tries < 200000 {
      let df = unsafe { fopen("$PRUNE_DONE".as_cstr(), "r".as_cstr()) }
      if !ptr_is_null(df) {
        let _ = unsafe { fclose(df) }
        saw = true
        break
      }
      let mut j = 0
      while j < 50000 { j = j + 1 }
      tries = tries + 1
    }
    if !saw {
      panic("BENCH_HANDSHAKE_TIMEOUT")
    }
    let sf = unsafe { fopen("$BENCH_SAW_DONE".as_cstr(), "w".as_cstr()) }
    if !ptr_is_null(sf) {
      let _ = unsafe { fclose(sf) }
    }
  } else {
    let _ = unsafe { fclose(rf) }
  }
  let mut s = 0
  let mut i = 0
  while i < 10000 {
    s = s + (i & 7)
    i = i + 1
  }
  let _ = s
}
EOF
# Warm the bench binary with a valid index.tsv (create PRUNE_DONE so warm-up doesn't wait)
touch "$PRUNE_DONE"
PION_CACHE_DIR="$CAS_BCONC" "$PIONC" bench --json --iters 1 --samples 1 "$TMP_DIR/b_slow.pion" > /dev/null
rm -f "$BENCH_READY" "$PRUNE_DONE" "$BENCH_SAW_DONE"
python3 -S - "$CAS_BCONC" "$PIONC" "$TMP_DIR/b_slow.pion" "$BENCH_READY" "$PRUNE_DONE" "$BENCH_SAW_DONE" <<'PY'
import json, os, subprocess, sys, time
cas, pionc, bfile, ready_p, done_p, saw_p = sys.argv[1:7]
assert os.path.isfile(os.path.join(cas, "index.tsv")), "index.tsv must exist before synchronized bench+prune"
bb_dir = os.path.join(cas, "benchbin")
pre_bins = [f for f in os.listdir(bb_dir) if not f.endswith(".syms") and not f.endswith(".o") and not f.endswith(".s")]
assert len(pre_bins) == 1, f"expected exactly 1 warmed bench binary before prune, got {pre_bins}"
expected_bin = pre_bins[0]
env_b = os.environ.copy()
env_b["PION_CACHE_DIR"] = cas
bench_proc = subprocess.Popen(
    [pionc, "bench", "--json", "--iters", "1", "--samples", "4", bfile],
    env=env_b, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
)
deadline = time.time() + 15.0
while not os.path.exists(ready_p) and time.time() < deadline:
    time.sleep(0.01)
assert os.path.exists(ready_p), "bench process did not reach active sampling window"
env_p = os.environ.copy()
env_p["PION_CACHE_DIR"] = cas
env_p["PION_CACHE_MAX_KB"] = "1"
pr = subprocess.run([pionc, "cache", "prune", "--json"], env=env_p, capture_output=True, text=True, check=True)
pr_info = json.loads(pr.stdout)
assert pr_info["ok"] is True, pr_info
# Assert the exact actively running bench binary was protected by pin and NOT evicted!
assert os.path.isfile(os.path.join(bb_dir, expected_bin)), f"active bench binary {expected_bin} was evicted during prune! {os.listdir(bb_dir)}"
open(done_p, "w").write("done")
out, err = bench_proc.communicate(timeout=30)
assert bench_proc.returncode == 0, f"bench failed under concurrent prune: rc={bench_proc.returncode} err={err}"
assert os.path.isfile(saw_p), "bench child did not observe PRUNE_DONE handshake!"
data = json.loads(out)
assert len(data["benchmarks"]) == 1, data

# Separate self-healing test: remove index.tsv and verify warm bench HIT restores benchbin: row
if os.path.exists(os.path.join(cas, "index.tsv")):
    os.remove(os.path.join(cas, "index.tsv"))
subprocess.run([pionc, "bench", "--json", "--iters", "1", "--samples", "1", bfile], env=env_b, capture_output=True, text=True, check=True)
idx_p = os.path.join(cas, "index.tsv")
assert os.path.isfile(idx_p), "warm bench HIT did not heal missing index.tsv!"
keys = [line.split("\t")[0] for line in open(idx_p) if line.strip()]
assert any(k.startswith("benchbin:") for k in keys), f"missing healed benchbin: in {keys}"
PY

# (6) Live pin held across `pionc run` child execution, lock-unavailable fallback,
#     and cold bench private execution when `pins/` is unavailable.
CAS6_RUN="$TMP_DIR/cas6_run"
mkdir -p "$CAS6_RUN"
cat > "$TMP_DIR/check_run_pin.pion" <<EOF
fn main(w : World) -> Unit {
  let entries = fs_list_dir(w, "$CAS6_RUN/pins")
  let mut has_pin = false
  let mut i = 0
  while i < entries.length() {
    if entries[i].ends_with(".pin") {
      has_pin = true
    }
    i = i + 1
  }
  if has_pin {
    io_println(w, "RUN_PIN_ALIVE")
  } else {
    io_println(w, "RUN_PIN_MISSING")
  }
}
EOF
OUT_RP="$(PION_CACHE_DIR="$CAS6_RUN" "$PIONC" run "$TMP_DIR/check_run_pin.pion")"
[ "$OUT_RP" = "RUN_PIN_ALIVE" ] || { echo "FAIL: pionc run did not hold pin across child execution: '$OUT_RP'" >&2; exit 1; }
python3 -S - "$CAS6_RUN" <<'PY'
import os, sys
pins = os.path.join(sys.argv[1], "pins")
left = [f for f in os.listdir(pins) if f.endswith(".pin") or f.endswith(".pin.lock")] if os.path.isdir(pins) else []
assert len(left) == 0, f"pionc run leaked pin files after exit: {left}"
PY

# index.tsv.lock unavailable (directory): default single-file wasm build & space-filename native run must still exit 0!
CAS6_NOLOCK="$TMP_DIR/cas6_nolock"
mkdir -p "$CAS6_NOLOCK/index.tsv.lock"
PION_CACHE_DIR="$CAS6_NOLOCK" "$PIONC" build --target wasm32 "$TMP_DIR/hello world.pion" > /dev/null
OUT_NL="$(PION_CACHE_DIR="$CAS6_NOLOCK" "$PIONC" run "$TMP_DIR/hello world.pion")"
[ "$OUT_NL" = "ok_space" ] || { echo "FAIL: native run failed with unavailable index.tsv.lock: '$OUT_NL'" >&2; exit 1; }

# pins/ unavailable (regular file): cold AND warm bench + run execute privately without publishing unpinned bin/benchbin or index.tsv!
CAS6_NOPINS="$TMP_DIR/cas6_nopins"
mkdir -p "$CAS6_NOPINS"
printf 'not-a-dir' > "$CAS6_NOPINS/pins"
PION_CACHE_DIR="$CAS6_NOPINS" "$PIONC" bench --json --iters 1 --samples 1 "$TMP_DIR/b.pion" > /dev/null
OUT_NP_RUN="$(PION_CACHE_DIR="$CAS6_NOPINS" "$PIONC" run "$TMP_DIR/hello world.pion")"
[ "$OUT_NP_RUN" = "ok_space" ] || { echo "FAIL: native run without pins/ failed: '$OUT_NP_RUN'" >&2; exit 1; }
if command -v node >/dev/null 2>&1; then
  OUT_NP_WRUN="$(PION_CACHE_DIR="$CAS6_NOPINS" "$PIONC" run --target wasm32 "$TMP_DIR/hello world.pion")"
  [ "$OUT_NP_WRUN" = "ok_space" ] || { echo "FAIL: wasm run without pins/ failed: '$OUT_NP_WRUN'" >&2; exit 1; }
fi
python3 -S - "$CAS6_NOPINS" <<'PY'
import os, sys
cas = sys.argv[1]
for b in ("benchbin", "bin"):
    d = os.path.join(cas, b)
    left = os.listdir(d) if os.path.isdir(d) else []
    assert left == [], f"run/bench without pins/ published unpinned artifacts in {b}/: {left}"
idx_p = os.path.join(cas, "index.tsv")
if os.path.isfile(idx_p):
    rows = [l for l in open(idx_p) if l.strip().startswith(("benchbin:", "nativebin:", "wasmbin:"))]
    assert rows == [], f"run/bench without pins/ registered shared bin in index.tsv: {rows}"
PY

# Blocked shared .o destination: `--emit-obj` MUST still export valid private .o (publish failure keeps src_tmp intact)!
CAS6_EMITOBJ="$TMP_DIR/cas6_emitobj"
mkdir -p "$CAS6_EMITOBJ"
PION_CACHE_DIR="$CAS6_EMITOBJ" "$PIONC" build --emit-obj "$TMP_DIR/emitted1.o" "$TMP_DIR/hello world.pion"
OBJ_NAME="$(ls "$CAS6_EMITOBJ/obj" | grep '\.o$' | head -n 1)"
[ -n "$OBJ_NAME" ] || { echo "FAIL: expected cached .o in cas6_emitobj/obj" >&2; exit 1; }
rm -f "$CAS6_EMITOBJ/obj/$OBJ_NAME"
mkdir -p "$CAS6_EMITOBJ/obj/$OBJ_NAME"
PION_CACHE_DIR="$CAS6_EMITOBJ" "$PIONC" build --emit-obj "$TMP_DIR/emitted2.o" "$TMP_DIR/hello world.pion"
[ -s "$TMP_DIR/emitted2.o" ] || { echo "FAIL: --emit-obj failed when shared .o path was blocked by a directory" >&2; exit 1; }

# Blocked benchbin target directory (pins/ & index.tsv.lock normal): bench MUST fail cleanly with 1 valid JSON object!
CAS6_BBDIR="$TMP_DIR/cas6_bbdir"
mkdir -p "$CAS6_BBDIR"
PION_CACHE_DIR="$CAS6_BBDIR" "$PIONC" bench --json --iters 1 --samples 1 "$TMP_DIR/b.pion" > /dev/null
python3 -S - "$CAS6_BBDIR" "$PIONC" "$TMP_DIR/b.pion" <<'PY'
import json, os, subprocess, sys
cas, pionc, bfile = sys.argv[1], sys.argv[2], sys.argv[3]
bb = os.path.join(cas, "benchbin")
bins = [f for f in os.listdir(bb) if not f.endswith((".o", ".s", ".ssa", ".syms"))]
assert len(bins) == 1, f"expected 1 bench binary, got {bins}"
target = os.path.join(bb, bins[0])
os.remove(target)
os.makedirs(target)
env = os.environ.copy()
env["PION_CACHE_DIR"] = cas
res = subprocess.run([pionc, "bench", "--json", "--iters", "1", "--samples", "1", bfile], env=env, capture_output=True, text=True)
assert res.returncode != 0, f"expected bench failure when benchbin target is a directory, got rc=0 stdout={res.stdout}"
doc = json.loads(res.stdout)
assert doc.get("ok") is False, f"expected ok:false JSON error, got {doc}"
PY
echo "(5-6) symlink CAS, strict bench+prune handshake, run live-pin, nolock/nopins/blocked-obj/blocked-benchbin -> OK"

# ---------------------------------------------------------------------------
# 7. Cross-toolchain `obj/cstub_*` and `obj/rc_*` adoption on automatic sweep
#    (reproduces CI `actions/cache/restore` of `obj/cstub_*` without `index.tsv`)
# ---------------------------------------------------------------------------
CSTUB_PKG="$TMP_DIR/cstub_pkg"
mkdir -p "$CSTUB_PKG/csrc"
cat > "$CSTUB_PKG/pion.toml" <<'EOF'
[package]
name = "cstub_pkg"
version = "0.1.0"

[link]
c_sources = ["csrc/helper.c"]
EOF
cat > "$CSTUB_PKG/csrc/helper.c" <<'EOF'
#include <stdint.h>
int64_t cstub_adopt_add(int64_t a, int64_t b) { return a + b; }
EOF
cat > "$CSTUB_PKG/main.pion" <<'EOF'
extern "C" fn cstub_adopt_add(a : Int, b : Int) -> Int

fn main(w : World) -> Unit {
  io_println(w, unsafe { cstub_adopt_add(19, 23) }.to_string())
}
EOF
CAS7_SRC="$TMP_DIR/cas7_src"
CAS7_CI="$TMP_DIR/cas7_ci"
OUTSIDE7="$TMP_DIR/outside7"
mkdir -p "$CAS7_SRC" "$CAS7_CI/obj" "$OUTSIDE7"
PION_CACHE_DIR="$CAS7_SRC" "$PIONC" build "$CSTUB_PKG" -o "$TMP_DIR/cstub_bin_src" > /dev/null
[ "$("$TMP_DIR/cstub_bin_src")" = "42" ] || { echo "FAIL: cstub_bin_src output" >&2; exit 1; }

python3 -S - "$CAS7_SRC" "$CAS7_CI" "$OUTSIDE7" <<'PY'
import os, shutil, sys, time
src_obj = os.path.join(sys.argv[1], "obj")
ci_obj = os.path.join(sys.argv[2], "obj")
outside = sys.argv[3]
old_t = time.time() - 7200  # 2 hours ago (like tar restore from actions/cache)

copied = []
for f in sorted(os.listdir(src_obj)):
    if (f.startswith("cstub_") and f.endswith(".o")) or (f.startswith("cstub_dep_") and f.endswith(".deps")):
        dst = os.path.join(ci_obj, f)
        shutil.copy2(os.path.join(src_obj, f), dst)
        os.utime(dst, (old_t, old_t))
        copied.append(f)
assert any(f.startswith("cstub_") and f.endswith(".o") for f in copied), f"missing cstub .o in {copied}"
assert any(f.startswith("cstub_dep_") and f.endswith(".deps") for f in copied), f"missing cstub_dep .deps in {copied}"

# Valid Windows-style rc_<64hex>.res restored without index.tsv (>1 MiB so PION_CACHE_MAX_MB=1 prune verifies LRU eviction)
rc_name = "rc_" + ("a1b2c3d4" * 8) + ".res"
rc_p = os.path.join(ci_obj, rc_name)
with open(rc_p, "wb") as fh:
    fh.write(b"R" * 1200000)
os.utime(rc_p, (old_t, old_t))

# Stale named artifacts are adopted too (any key's `<key>.o`); only the empty one is swept:
for bad_name, data in [
    ("auto_stale_orphan7.o", b"A" * 1024),
    ("cstub_short.o", b"B" * 1024),
    ("cstub_" + ("0" * 64) + ".o", b""),  # 0-byte corrupt cstub must be swept
]:
    p = os.path.join(ci_obj, bad_name)
    with open(p, "wb") as fh:
        fh.write(data)
    os.utime(p, (old_t, old_t))

# Symlink with valid cstub_<64hex>.o name MUST NOT be adopted or followed or target touched
ext_target = os.path.join(outside, "ext_cstub_secret.o")
with open(ext_target, "wb") as fh:
    fh.write(b"SECRET" * 512)
sym_name = "cstub_" + ("f" * 64) + ".o"
os.symlink(ext_target, os.path.join(ci_obj, sym_name))
PY

# First run: an UNRELATED pure-Pion build triggers automatic post-run orphan sweep on CAS7_CI (no index.tsv yet!)
PION_CACHE_DIR="$CAS7_CI" "$PIONC" build "$TMP_DIR/hello world.pion" -o "$TMP_DIR/unrelated7" > /dev/null

python3 -S - "$CAS7_SRC" "$CAS7_CI" "$OUTSIDE7" <<'PY'
import os, sys
src_obj = os.path.join(sys.argv[1], "obj")
ci_cas = sys.argv[2]
ci_obj = os.path.join(ci_cas, "obj")
outside = sys.argv[3]

expected_keys = []
for f in sorted(os.listdir(src_obj)):
    if f.startswith("cstub_") and f.endswith(".o"):
        p = os.path.join(ci_obj, f)
        assert os.path.isfile(p) and os.path.getsize(p) > 0, f"restored cstub .o was deleted: {f}"
        expected_keys.append((f[:-2], os.path.getsize(p)))
    elif f.startswith("cstub_dep_") and f.endswith(".deps"):
        p = os.path.join(ci_obj, f)
        assert os.path.isfile(p) and os.path.getsize(p) > 0, f"restored cstub .deps was deleted: {f}"
        expected_keys.append((f[:-5], os.path.getsize(p)))

rc_key = "rc_" + ("a1b2c3d4" * 8)
rc_p = os.path.join(ci_obj, rc_key + ".res")
assert os.path.isfile(rc_p) and os.path.getsize(rc_p) == 1200000, "restored rc_.res was deleted"
expected_keys.append((rc_key, 1200000))

# 0-byte files must have been swept; other stale named artifacts are adopted
for swept in ("cstub_" + ("0" * 64) + ".o",):
    assert not os.path.exists(os.path.join(ci_obj, swept)), f"expected {swept} to be swept"
for kept in ("auto_stale_orphan7", "cstub_short"):
    assert os.path.isfile(os.path.join(ci_obj, kept + ".o")), f"expected {kept}.o to be adopted, not swept"
    expected_keys.append((kept, 1024))

# Symlink must remain untouched and NOT adopted
sym_key = "cstub_" + ("f" * 64)
assert os.path.islink(os.path.join(ci_obj, sym_key + ".o")), "symlink cstub was deleted"
assert os.path.isfile(os.path.join(outside, "ext_cstub_secret.o")), "symlink outside target touched"

# Every valid restored cstub/rc file must now be adopted into index.tsv with exact size
idx_map = {}
for line in open(os.path.join(ci_cas, "index.tsv")):
    parts = line.rstrip("\n").split("\t")
    if len(parts) == 3:
        idx_map[parts[0]] = (int(parts[1]), int(parts[2]))
assert sym_key not in idx_map, f"symlink key was falsely adopted into index.tsv: {sym_key}"
for k, sz in expected_keys:
    assert k in idx_map, f"expected {k} to be adopted into index.tsv, got keys={list(idx_map.keys())}"
    assert idx_map[k][0] == sz, f"adopted size mismatch for {k}: got {idx_map[k][0]}, expected {sz}"
PY

# Second run: building cstub_pkg against CAS7_CI MUST get 100% cstub HIT (no recompilation)
TRACE7="$(PION_CACHE_DIR="$CAS7_CI" PION_CAS_TRACE=1 "$PIONC" build "$CSTUB_PKG" -o "$TMP_DIR/cstub_bin_ci" 2>&1)"
printf '%s\n' "$TRACE7" | grep -q '\[cas\] cstub=.* HIT ' || {
  echo "FAIL: restored cstub was not a CAS HIT after unrelated build: $TRACE7" >&2
  exit 1
}
[ "$("$TMP_DIR/cstub_bin_ci")" = "42" ] || { echo "FAIL: cstub_bin_ci output" >&2; exit 1; }

# Adopted entries participate in normal LRU eviction under tight PION_CACHE_MAX_MB
PION_CACHE_DIR="$CAS7_CI" PION_CACHE_MAX_MB=1 "$PIONC" cache prune --json > /dev/null
python3 -S - "$CAS7_CI" <<'PY'
import os, sys
ci_obj = os.path.join(sys.argv[1], "obj")
rc_p = os.path.join(ci_obj, "rc_" + ("a1b2c3d4" * 8) + ".res")
assert not os.path.exists(rc_p), "adopted rc_.res was not evicted under PION_CACHE_MAX_MB=1"
PY

# Explicit `pionc cache prune` on a freshly restored cstub/rc cache (no index.tsv) MUST
# adopt valid entries before LRU trimming (keep under budget, evict if over budget, sweep bad orphans)
CAS7_PRUNE="$TMP_DIR/cas7_prune"
mkdir -p "$CAS7_PRUNE/obj"
python3 -S - "$CAS7_PRUNE" <<'PY'
import os, sys, time
obj = os.path.join(sys.argv[1], "obj")
old_t = time.time() - 7200
h1 = "1122334455667788" * 4
h2 = "8877665544332211" * 4
for name, data in [
    (f"cstub_{h1}.o", b"C" * 4096),
    (f"cstub_dep_{h1}.deps", b"v3\n"),
    (f"rc_{h2}.res", b"R" * 1200000),
    ("stale_prune_bad.o", b"X" * 1024),
    (f"cstub_{'0' * 64}.o", b""),
]:
    p = os.path.join(obj, name)
    with open(p, "wb") as fh:
        fh.write(data)
    os.utime(p, (old_t, old_t))
PY
PION_CACHE_DIR="$CAS7_PRUNE" "$PIONC" cache prune --json > /dev/null
python3 -S - "$CAS7_PRUNE" <<'PY'
import os, sys
cas = sys.argv[1]
obj = os.path.join(cas, "obj")
h1 = "1122334455667788" * 4
h2 = "8877665544332211" * 4
assert os.path.isfile(os.path.join(obj, f"cstub_{h1}.o")), "cache prune deleted valid restored cstub .o under budget"
assert os.path.isfile(os.path.join(obj, f"cstub_dep_{h1}.deps")), "cache prune deleted valid restored cstub .deps under budget"
assert os.path.isfile(os.path.join(obj, f"rc_{h2}.res")), "cache prune deleted valid restored rc .res under budget"
assert os.path.isfile(os.path.join(obj, "stale_prune_bad.o")), "cache prune swept an adoptable named artifact"
assert not os.path.exists(os.path.join(obj, f"cstub_{'0' * 64}.o")), "cache prune missed 0-byte cstub"
idx = {l.split("\t")[0]: int(l.split("\t")[1]) for l in open(os.path.join(cas, "index.tsv")) if len(l.split("\t")) == 3}
assert idx.get(f"cstub_{h1}") == 4096 and idx.get(f"cstub_dep_{h1}") == 3 and idx.get(f"rc_{h2}") == 1200000 and idx.get("stale_prune_bad") == 1024, idx
PY
PION_CACHE_DIR="$CAS7_PRUNE" PION_CACHE_MAX_MB=1 "$PIONC" cache prune --json > /dev/null
python3 -S - "$CAS7_PRUNE" <<'PY'
import os, sys
obj = os.path.join(sys.argv[1], "obj")
h2 = "8877665544332211" * 4
assert not os.path.exists(os.path.join(obj, f"rc_{h2}.res")), "cache prune --max-mb=1 failed to evict adopted >1MiB rc_.res"
PY
echo "(7) cross-toolchain cstub/rc adoption on automatic orphan sweep & cache prune + HIT + LRU eviction -> OK"

echo "PASS: cas_orphan_gc_and_quota"
