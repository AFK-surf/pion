#!/bin/sh
# E2E: `pionc test --no-run [-o <out>]` and decoupled dependency cache env vars
# (`PION_DEP_CACHE_DIR`, `PION_GIT_CACHE_DIR`, `PION_REGISTRY_CACHE_DIR`).
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  *) PIONC="$(CDPATH= cd -- "$(dirname -- "$PIONC")" && pwd)/$(basename -- "$PIONC")" ;;
esac

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# ---------------------------------------------------------------------------
# 1. Single package `--no-run` (dev + --release), failing test NOT executed,
#    exact ordered test list, direct binary index invocation, warm CAS HIT.
# ---------------------------------------------------------------------------
PKG1="$TMP/pkg1"
mkdir -p "$PKG1/src"
cat > "$PKG1/pion.toml" <<'EOF'
[package]
name = "norun_pkg"
version = "0.1.0"
EOF
cat > "$PKG1/src/lib.pion" <<'EOF'
pub fn add(a : Int, b : Int) -> Int {
  a + b
}
EOF
cat > "$PKG1/lib_test.pion" <<'EOF'
test "alpha" {
  debug_assert(add(2, 3) == 5, "alpha")
}

test "beta_panics" {
  panic("beta_panics must not execute under --no-run")
}

test "gamma" {
  if add(10, 20) != 30 {
    panic("gamma")
  }
}
EOF

CAS1="$TMP/cas1"
OUT_JSON="$TMP/pkg1_norun.json"
PION_CACHE_DIR="$CAS1" "$PIONC" test --no-run --json "$PKG1" > "$OUT_JSON"
python3 - "$OUT_JSON" <<'PYEOF'
import json, os, subprocess, sys
d = json.load(open(sys.argv[1]))
assert d["ok"] is True and d["no_run"] is True and d["release"] is False, d
assert d["packages"] == ["norun_pkg"], d
assert d["deps_skipped"] == 0, d
assert len(d["binaries"]) == 1, d
b = d["binaries"][0]
assert b["package"] == "norun_pkg", b
assert b["tests"] == ["alpha", "beta_panics", "gamma"], b
assert b["selected"] == [0, 1, 2], b
bin_path = b["binary"]
assert os.path.isfile(bin_path), f"missing binary {bin_path}"
assert subprocess.run([bin_path, "0"]).returncode == 0, "idx 0 failed"
assert subprocess.run([bin_path, "2"]).returncode == 0, "idx 2 failed"
assert subprocess.run([bin_path, "1"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode != 0, "idx 1 did not panic"
PYEOF

# Warm second run hits testmeta CAS without rebuilding
PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS1" "$PIONC" test --no-run --json "$PKG1" > "$TMP/pkg1_warm.json" 2>"$TMP/pkg1_warm.trace"
grep -q 'testmeta=norun_pkg HIT bin=' "$TMP/pkg1_warm.trace"

# Text mode output
PION_CACHE_DIR="$CAS1" "$PIONC" test --no-run "$PKG1" > "$TMP/pkg1_text.out"
grep -q 'built norun_pkg (3 test(s)):' "$TMP/pkg1_text.out"
grep -q 'test build: ok. 1 binary(ies), 3 test(s) (not run)' "$TMP/pkg1_text.out"

# Release mode + `-o <out>` atomic copy out of CAS (survives CAS deletion)
OUT_BIN="$TMP/exported/my_test_bin"
PION_CACHE_DIR="$CAS1" "$PIONC" test --release --no-run --json -o "$OUT_BIN" "$PKG1" > "$TMP/pkg1_rel_out.json"
rm -rf "$CAS1"
python3 - "$TMP/pkg1_rel_out.json" "$OUT_BIN" <<'PYEOF'
import json, os, subprocess, sys
d = json.load(open(sys.argv[1]))
want = sys.argv[2]
assert d["ok"] is True and d["no_run"] is True and d["release"] is True, d
b = d["binaries"][0]
assert b["binary"] == want or b["binary"] == want + ".exe", (b["binary"], want)
assert os.path.isfile(b["binary"]), f"exported binary missing: {b['binary']}"
assert subprocess.run([b["binary"], "0"]).returncode == 0
assert subprocess.run([b["binary"], "2"]).returncode == 0
assert subprocess.run([b["binary"], "1"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode != 0
PYEOF

# ---------------------------------------------------------------------------
# 2. Tiny CAS budget (`PION_CACHE_MAX_KB=1`): keep_keys protects returned testbin
# ---------------------------------------------------------------------------
CAS_TINY="$TMP/cas_tiny"
PION_CACHE_DIR="$CAS_TINY" PION_CACHE_MAX_KB=1 "$PIONC" test --no-run --json "$PKG1" > "$TMP/pkg1_tiny.json"
python3 - "$TMP/pkg1_tiny.json" <<'PYEOF'
import json, os, subprocess, sys
d = json.load(open(sys.argv[1]))
bin_path = d["binaries"][0]["binary"]
assert os.path.isfile(bin_path), f"eviction deleted returned testbin: {bin_path}"
assert subprocess.run([bin_path, "0"]).returncode == 0
PYEOF

# ---------------------------------------------------------------------------
# 3. `--filter`, multi-package workspace, bare `.pion` file, and `-o` error guards
# ---------------------------------------------------------------------------
CAS2="$TMP/cas2"
PION_CACHE_DIR="$CAS2" "$PIONC" test --no-run --filter gamma --json "$PKG1" > "$TMP/pkg1_flt.json"
python3 - "$TMP/pkg1_flt.json" <<'PYEOF'
import json, subprocess, sys
d = json.load(open(sys.argv[1]))
b = d["binaries"][0]
assert b["tests"] == ["alpha", "beta_panics", "gamma"], b
assert b["selected"] == [2], b
assert subprocess.run([b["binary"], "2"]).returncode == 0
PYEOF

# Zero matches under --filter: succeeds without -o, fails cleanly with -o
PION_CACHE_DIR="$CAS2" "$PIONC" test --no-run --filter __no_such_test__ --json "$PKG1" > "$TMP/pkg1_flt0.json"
python3 - "$TMP/pkg1_flt0.json" <<'PYEOF'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["ok"] is True and d["binaries"] == [], d
PYEOF
if PION_CACHE_DIR="$CAS2" "$PIONC" test --no-run --filter __no_such_test__ -o "$TMP/should_not_exist" --json "$PKG1" > "$TMP/err_flt0.json" 2>&1; then
  echo "FAIL: -o with 0 matched tests unexpectedly succeeded" >&2
  exit 1
fi
[ ! -e "$TMP/should_not_exist" ]

# -o without --no-run must fail
if PION_CACHE_DIR="$CAS2" "$PIONC" test -o "$TMP/bad_out" --json "$PKG1" > "$TMP/err_no_norun.json" 2>&1; then
  echo "FAIL: -o without --no-run unexpectedly succeeded" >&2
  exit 1
fi
grep -q -- '--output/-o requires --no-run' "$TMP/err_no_norun.json"

# -o pointing to existing directory must fail
mkdir -p "$TMP/dir_target"
if PION_CACHE_DIR="$CAS2" "$PIONC" test --no-run -o "$TMP/dir_target" --json "$PKG1" > "$TMP/err_dir.json" 2>&1; then
  echo "FAIL: -o directory unexpectedly succeeded" >&2
  exit 1
fi

# Workspace with 2 tested packages + 1 zero-test package
WS="$TMP/ws"
mkdir -p "$WS/pkg_a/src" "$WS/pkg_b/src" "$WS/pkg_zero/src"
cat > "$WS/pion.toml" <<'EOF'
[workspace]
members = ["pkg_a", "pkg_b", "pkg_zero"]
EOF
cat > "$WS/pkg_a/pion.toml" <<'EOF'
[package]
name = "pkg_a"
version = "0.1.0"
EOF
cat > "$WS/pkg_a/src/lib.pion" <<'EOF'
pub fn a() -> Int { 1 }
EOF
cat > "$WS/pkg_a/a_test.pion" <<'EOF'
test "a1" { debug_assert(a() == 1, "a1") }
EOF
cat > "$WS/pkg_b/pion.toml" <<'EOF'
[package]
name = "pkg_b"
version = "0.1.0"
EOF
cat > "$WS/pkg_b/src/lib.pion" <<'EOF'
pub fn b() -> Int { 2 }
EOF
cat > "$WS/pkg_b/b_test.pion" <<'EOF'
test "b1" { debug_assert(b() == 2, "b1") }
EOF
cat > "$WS/pkg_zero/pion.toml" <<'EOF'
[package]
name = "pkg_zero"
version = "0.1.0"
EOF
cat > "$WS/pkg_zero/src/lib.pion" <<'EOF'
pub fn z() -> Int { 0 }
EOF

PION_CACHE_DIR="$CAS2" "$PIONC" test --no-run --json "$WS" > "$TMP/ws_norun.json"
python3 - "$TMP/ws_norun.json" <<'PYEOF'
import json, subprocess, sys
d = json.load(open(sys.argv[1]))
assert d["ok"] is True and d["no_run"] is True, d
assert len(d["binaries"]) == 2, d
names = [b["package"] for b in d["binaries"]]
assert names == ["pkg_a", "pkg_b"], names
for b in d["binaries"]:
    assert subprocess.run([b["binary"], "0"]).returncode == 0
PYEOF

# Multi-binary workspace with -o must fail cleanly without creating file
if PION_CACHE_DIR="$CAS2" "$PIONC" test --no-run -o "$TMP/ws_multi_out" --json "$WS" > "$TMP/err_ws_multi.json" 2>&1; then
  echo "FAIL: -o with 2 binaries unexpectedly succeeded" >&2
  exit 1
fi
[ ! -e "$TMP/ws_multi_out" ]

# Selecting one package with -p + -o succeeds
PION_CACHE_DIR="$CAS2" "$PIONC" test --no-run -p pkg_b --output="$TMP/ws_b_bin" --json "$WS" > "$TMP/ws_b.json"
python3 - "$TMP/ws_b.json" <<'PYEOF'
import json, subprocess, sys
d = json.load(open(sys.argv[1]))
assert len(d["binaries"]) == 1 and d["binaries"][0]["package"] == "pkg_b", d
assert subprocess.run([d["binaries"][0]["binary"], "0"]).returncode == 0
PYEOF

# Bare .pion file with --no-run -o (and overlap guard)
BARE="$TMP/bare_test.pion"
cat > "$BARE" <<'EOF'
test "bare_ok" {
  debug_assert(1 + 1 == 2, "ok")
}
test "bare_boom" {
  panic("must not run")
}
EOF
if PION_CACHE_DIR="$CAS2" "$PIONC" test --no-run -o "$BARE" --json "$BARE" > "$TMP/err_overlap.json" 2>&1; then
  echo "FAIL: -o overlapping input file unexpectedly succeeded" >&2
  exit 1
fi
PION_CACHE_DIR="$CAS2" "$PIONC" test --no-run -o "$TMP/bare_bin" --json "$BARE" > "$TMP/bare.json"
python3 - "$TMP/bare.json" <<'PYEOF'
import json, subprocess, sys
d = json.load(open(sys.argv[1]))
assert d["ok"] is True and d["no_run"] is True and len(d["binaries"]) == 1, d
b = d["binaries"][0]
assert b["tests"] == ["bare_ok", "bare_boom"], b
assert subprocess.run([b["binary"], "0"]).returncode == 0
PYEOF

# Bare .pion file with --no-run WITHOUT -o under aggressive quota (keep_keys)
PION_CACHE_DIR="$CAS2" PION_CACHE_MAX_KB=1 "$PIONC" test --no-run --json "$BARE" > "$TMP/bare_cas.json"
python3 - "$TMP/bare_cas.json" <<'PYEOF'
import json, os, subprocess, sys
d = json.load(open(sys.argv[1]))
assert d["ok"] is True and len(d["binaries"]) == 1, d
bp = d["binaries"][0]["binary"]
assert os.path.isfile(bp), f"bare CAS testbin missing: {bp}"
assert subprocess.run([bp, "0"]).returncode == 0
PYEOF

# Partial multi-root failure in text mode must exit non-zero, build good, and NOT report "test build: ok."
P_GOOD="$TMP/p_good"
P_BAD="$TMP/p_bad"
mkdir -p "$P_GOOD/src" "$P_BAD/src"
cat > "$P_GOOD/pion.toml" <<'EOF'
[package]
name = "good"
version = "0.1.0"
EOF
cat > "$P_GOOD/src/lib.pion" <<'EOF'
test "good_ok" { debug_assert(true, "ok") }
EOF
cat > "$P_BAD/pion.toml" <<'EOF'
[package]
name = "bad"
version = "0.1.0"
EOF
cat > "$P_BAD/src/lib.pion" <<'EOF'
test "bad_err" { let x : Int = "not_an_int" }
EOF
if PION_CACHE_DIR="$CAS2" "$PIONC" test --no-run "$P_GOOD" "$P_BAD" > "$TMP/partial_out.txt" 2> "$TMP/partial_err.txt"; then
  echo "FAIL: partial multi-root failure unexpectedly exited 0" >&2
  exit 1
fi
python3 - "$TMP/partial_out.txt" <<'PYEOF'
import sys
txt = open(sys.argv[1]).read()
assert "built good " in txt, f"expected good binary built: {txt!r}"
assert "test build: ok." not in txt, f"misleading ok line on failure: {txt!r}"
assert "test build: FAILED." in txt, f"expected FAILED summary: {txt!r}"
PYEOF

# ---------------------------------------------------------------------------
# 4. `--target wasm32 --no-run` (must succeed even without `node` in PATH!)
# ---------------------------------------------------------------------------
NO_NODE_DIR="$TMP/no_node_bin"
mkdir -p "$NO_NODE_DIR"
WASM_OUT="$TMP/pkg1_test.wasm"
PATH="$NO_NODE_DIR" PION_CACHE_DIR="$CAS2" "$PIONC" test --target wasm32 --no-run -o "$WASM_OUT" --json "$PKG1" > "$TMP/wasm_norun.json"
python3 - "$TMP/wasm_norun.json" "$WASM_OUT" <<'PYEOF'
import json, os, shutil, subprocess, sys
d = json.load(open(sys.argv[1]))
want = sys.argv[2]
assert d["ok"] is True and d["no_run"] is True and d["target"] == "wasm32", d
assert d["binaries"][0]["binary"] == want, d
assert d["binaries"][0]["tests"] == ["alpha", "beta_panics", "gamma"], d
raw = open(want, "rb").read(4)
assert raw == b"\x00asm", f"not a wasm module: {raw!r}"
if shutil.which("node") and d.get("wasm_rt") and os.path.isfile(d["wasm_rt"]):
    assert subprocess.run(["node", d["wasm_rt"], want, "0"]).returncode == 0
    assert subprocess.run(["node", d["wasm_rt"], want, "2"]).returncode == 0
PYEOF

# ---------------------------------------------------------------------------
# 5. Decoupled dependency cache: PION_DEP_CACHE_DIR / PION_GIT_CACHE_DIR /
#    PION_REGISTRY_CACHE_DIR + offline rebuild after wiping PION_CACHE_DIR
# ---------------------------------------------------------------------------
GIT_DEP_SRC="$TMP/dep_repo"
mkdir -p "$GIT_DEP_SRC/src"
cat > "$GIT_DEP_SRC/pion.toml" <<'EOF'
[package]
name = "gdep"
version = "0.1.0"
EOF
cat > "$GIT_DEP_SRC/src/lib.pion" <<'EOF'
pub fn magic() -> Int { 77 }
EOF
git -C "$GIT_DEP_SRC" init -q
git -C "$GIT_DEP_SRC" config user.email "test@example.com"
git -C "$GIT_DEP_SRC" config user.name "Test"
git -C "$GIT_DEP_SRC" add .
git -C "$GIT_DEP_SRC" commit -q -m "init"
DEP_REV="$(git -C "$GIT_DEP_SRC" rev-parse HEAD)"

REG_REPO="$TMP/reg_repo"
mkdir -p "$REG_REPO/index"
cat > "$REG_REPO/catalog.json" <<'EOF'
{
  "schema_version": 1,
  "packages": [
    {
      "name": "gdep",
      "version": "0.1.0",
      "summary": "local git test package",
      "keywords": ["test"],
      "deps": []
    }
  ]
}
EOF
cat > "$REG_REPO/index/gdep.toml" <<EOF
name = "gdep"
git = "file://$GIT_DEP_SRC"
rev = "$DEP_REV"
EOF
git -C "$REG_REPO" init -q
git -C "$REG_REPO" config user.email "test@example.com"
git -C "$REG_REPO" config user.name "Test"
git -C "$REG_REPO" add .
git -C "$REG_REPO" commit -q -m "init registry"

APP_GIT="$TMP/app_git"
mkdir -p "$APP_GIT/src"
cat > "$APP_GIT/pion.toml" <<EOF
[package]
name = "app_git"
version = "0.1.0"

[dependencies]
gdep = { git = "file://$GIT_DEP_SRC", rev = "$DEP_REV" }
EOF
cat > "$APP_GIT/src/lib.pion" <<'EOF'
import "gdep"

pub fn get_val() -> Int {
  gdep::magic()
}
EOF
cat > "$APP_GIT/app_test.pion" <<'EOF'
test "uses_git_dep" {
  debug_assert(get_val() == 77, "magic")
}
EOF

CAS_A="$TMP/cas_a"
CAS_B="$TMP/cas_b"
DEP_CACHE="$TMP/dep_cache"
GIT_OVR="$TMP/git_override"
REG_OVR="$TMP/reg_override"

# Populate via PION_DEP_CACHE_DIR (must NOT create $CAS_A/git or $CAS_A/registry)
PION_CACHE_DIR="$CAS_A" PION_DEP_CACHE_DIR="$DEP_CACHE" "$PIONC" fetch --json "$APP_GIT" > "$TMP/fetch.json"
PION_CACHE_DIR="$CAS_A" PION_DEP_CACHE_DIR="$DEP_CACHE" "$PIONC" test --no-run --json "$APP_GIT" > "$TMP/app_git_a.json"
PION_CACHE_DIR="$CAS_A" PION_DEP_CACHE_DIR="$DEP_CACHE" "$PIONC" search --json --registry "file://$REG_REPO" gdep > "$TMP/search_a.json"

[ -d "$DEP_CACHE/git" ]
[ -d "$DEP_CACHE/registry" ]
[ ! -e "$CAS_A/git" ]
[ ! -e "$CAS_A/registry" ]

# cache stats reports exact decoupled paths
PION_CACHE_DIR="$CAS_A" PION_DEP_CACHE_DIR="$DEP_CACHE" "$PIONC" cache stats --json > "$TMP/stats_dep.json"
python3 - "$TMP/stats_dep.json" "$DEP_CACHE" <<'PYEOF'
import json, os, sys
d = json.load(open(sys.argv[1]))
dep = os.path.realpath(sys.argv[2])
assert d["ok"] is True, d
assert os.path.realpath(d["git_cache_dir"]) == os.path.join(dep, "git"), d
assert os.path.realpath(d["registry_cache_dir"]) == os.path.join(dep, "registry"), d
assert d["git"]["files"] > 0, d
PYEOF

# `cache clear` (without --all) preserves PION_DEP_CACHE_DIR
PION_CACHE_DIR="$CAS_A" PION_DEP_CACHE_DIR="$DEP_CACHE" "$PIONC" cache clear --json > "$TMP/clear_build.json"
[ -d "$DEP_CACHE/git" ]
[ -d "$DEP_CACHE/registry" ]

# Fresh empty PION_CACHE_DIR ($CAS_B) + same PION_DEP_CACHE_DIR builds --offline with zero git re-clone!
PION_CACHE_DIR="$CAS_B" PION_DEP_CACHE_DIR="$DEP_CACHE" "$PIONC" test --offline --no-run --json "$APP_GIT" > "$TMP/app_git_b.json"
python3 - "$TMP/app_git_b.json" <<'PYEOF'
import json, subprocess, sys
d = json.load(open(sys.argv[1]))
assert d["ok"] is True and len(d["binaries"]) == 1, d
assert subprocess.run([d["binaries"][0]["binary"], "0"]).returncode == 0
PYEOF
[ ! -e "$CAS_B/git" ]

# Specific overrides take precedence over PION_DEP_CACHE_DIR
PION_CACHE_DIR="$CAS_B" PION_DEP_CACHE_DIR="$DEP_CACHE" PION_GIT_CACHE_DIR="$GIT_OVR" PION_REGISTRY_CACHE_DIR="$REG_OVR" \
  "$PIONC" cache stats --json > "$TMP/stats_ovr.json"
python3 - "$TMP/stats_ovr.json" "$GIT_OVR" "$REG_OVR" <<'PYEOF'
import json, os, sys
d = json.load(open(sys.argv[1]))
assert os.path.realpath(d["git_cache_dir"]) == os.path.realpath(sys.argv[2]), d
assert os.path.realpath(d["registry_cache_dir"]) == os.path.realpath(sys.argv[3]), d
PYEOF

# `cache prune --git-max-mb 0` prunes decoupled git checkouts cleanly
PION_CACHE_DIR="$CAS_B" PION_DEP_CACHE_DIR="$DEP_CACHE" PION_GIT_PRUNE_GRACE_MS=0 "$PIONC" cache prune --git-max-mb 0 --json > "$TMP/prune_dep.json"
python3 - "$TMP/prune_dep.json" <<'PYEOF'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["ok"] is True and d["git_evicted"] >= 1 and d["git_after_bytes"] == 0, d
PYEOF

# `cache clear --all` clears decoupled dep cache too
PION_CACHE_DIR="$CAS_B" PION_DEP_CACHE_DIR="$DEP_CACHE" "$PIONC" cache clear --all --json > "$TMP/clear_all.json"
[ ! -e "$DEP_CACHE/git" ]
[ ! -e "$DEP_CACHE/registry" ]

# Symlinked `pins` dir must emit an explicit stderr warning (no silent CAS publish degradation)
CAS_SYMPINS="$TMP/cas_sympins"
REAL_PINS="$TMP/real_pins"
mkdir -p "$CAS_SYMPINS" "$REAL_PINS"
ln -s "$REAL_PINS" "$CAS_SYMPINS/pins"
PION_CACHE_DIR="$CAS_SYMPINS" "$PIONC" test --no-run --json "$PKG1" > "$TMP/sympins.json" 2> "$TMP/sympins.err"
python3 - "$TMP/sympins.json" "$TMP/sympins.err" <<'PYEOF'
import json, sys
d = json.load(open(sys.argv[1]))
err = open(sys.argv[2]).read()
assert d["ok"] is True and d["no_run"] is True, d
assert "warning: CAS pins path" in err and "symlink" in err, f"missing symlink pins warning: {err!r}"
PYEOF

echo "[PASS] test_norun_and_dep_cache e2e: --no-run, -o, wasm32, keep_keys, PION_DEP/GIT/REGISTRY_CACHE_DIR, pins symlink warning"
