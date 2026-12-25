#!/bin/sh
# E2E: per-package reachability fingerprint CAS cache (`reachfp/`).
# Verifies:
#   1. Cold miss writes `reachfp/<64 hex>` and records `reachfp:<64 hex>` in `index.tsv`.
#   2. Warm hit reports `hit=1` and emits byte-identical `reach-snap-v1` JSON.
#   3. Corrupt, truncated, and symlinked `reachfp/` entries fail closed as misses and self-heal.
#   4. Dependency edits and test-name edits miss and invalidate the old entry key.
#   5. `cache pack-ci` keeps `reachfp/` by default, `--drop-reachfp` removes it,
#      and `cache clear` removes all files including unindexed junk.
#   6. Runs with `PION_NO_TEST_CACHE=1` and no reach flags write zero `reachfp/` entries.
#
# Usage: sh tests/e2e/reachfp_cache/run_e2e.sh <pionc>
set -eu

if [ "$#" -lt 1 ]; then
  echo "usage: $0 <pionc>" >&2
  exit 2
fi
PIONC="$1"
case "$PIONC" in
  /*) ;;
  *) PIONC="$PWD/$PIONC" ;;
esac
[ -x "$PIONC" ] || { echo "FAIL (reachfp_cache): pionc not executable: $PIONC" >&2; exit 2; }

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

fail() {
  echo "FAIL (reachfp_cache): $*" >&2
  exit 1
}

CAS="$TMP_DIR/cas"
WS="$TMP_DIR/ws"
mkdir -p "$CAS" "$WS/dep" "$WS/app"

cat > "$WS/pion.toml" <<'EOF'
[workspace]
members = ["dep", "app"]
EOF

cat > "$WS/dep/pion.toml" <<'EOF'
[package]
name = "dep"
version = "0.1.0"
EOF

cat > "$WS/dep/lib.pion" <<'EOF'
pub fn add_one(x : Int) -> Int { x + 1 }
pub fn keep_two() -> Int { 2 }
EOF

cat > "$WS/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
dep = { path = "../dep" }
EOF

cat > "$WS/app/main.pion" <<'EOF'
import "dep"

pub fn run() -> Int { dep::add_one(41) }
pub fn stable() -> Int { dep::keep_two() }
pub fn main() -> Int { run() }
EOF

cat > "$WS/app/main_test.pion" <<'EOF'
test "uses add_one" {
  if run() != 42 { panic("bad") }
}

test "uses stable\\path" {
  if stable() != 2 { panic("bad") }
}
EOF

n_entries() {
  if [ ! -d "$CAS/reachfp" ]; then
    echo 0
    return
  fi
  find "$CAS/reachfp" -maxdepth 1 -type f | wc -l | tr -d ' '
}

expect_line() {
  grep -F "$2" "$1" > /dev/null || fail "$3: expected '$2' in:\n$(cat "$1")"
}

echo "=== [1/6] Cold miss writes reachfp/ entry and index row ==="
SNAP1="$TMP_DIR/snap1.json"
PION_CACHE_DIR="$CAS" PION_CAS_TRACE=1 "$PIONC" test --write-reach "$SNAP1" "$WS/app" > /dev/null 2> "$TMP_DIR/t1.err" || fail "cold write-reach"
expect_line "$TMP_DIR/t1.err" "[cas] reachfp=app hit=0" "cold miss"
[ "$(n_entries)" = "1" ] || fail "expected 1 reachfp entry, got $(n_entries)"
ENTRY1="$(find "$CAS/reachfp" -maxdepth 1 -type f)"
NAME1="$(basename "$ENTRY1")"
grep -F "reachfp:$NAME1" "$CAS/index.tsv" > /dev/null || fail "missing reachfp:$NAME1 in index.tsv"

echo "=== [2/6] Warm hit produces identical reach-snap-v1 JSON ==="
SNAP2="$TMP_DIR/snap2.json"
PION_CACHE_DIR="$CAS" PION_CAS_TRACE=1 "$PIONC" test --write-reach "$SNAP2" "$WS/app" > /dev/null 2> "$TMP_DIR/t2.err" || fail "warm write-reach"
expect_line "$TMP_DIR/t2.err" "[cas] reachfp=app hit=1" "warm hit"
cmp -s "$SNAP1" "$SNAP2" || { diff "$SNAP1" "$SNAP2" >&2 || true; fail "warm snapshot differs from cold"; }
PION_CACHE_DIR="$CAS" PION_CAS_TRACE=1 "$PIONC" test --affected-from "$SNAP1" --json "$WS/app" > "$TMP_DIR/aff1.json" 2> "$TMP_DIR/t2b.err" || fail "warm affected-from"
expect_line "$TMP_DIR/t2b.err" "[cas] reachfp=app hit=1" "warm affected-from hit"
python3 -I - "$TMP_DIR/aff1.json" <<'PY' || fail "warm affected-from JSON"
import json, sys
d = json.loads(open(sys.argv[1]).read())
assert d["ok"] is True, d
pkgs = d["selection"]["packages"]
assert len(pkgs) == 1 and pkgs[0]["fallback_reason"] is None and pkgs[0]["selected"] == 0, pkgs
PY

echo "=== [3/6] Corrupt, truncated, and symlinked entries fail closed and self-heal ==="
cp "$ENTRY1" "$TMP_DIR/entry1.orig"
# Flip one byte inside the payload.
python3 -SI - "$ENTRY1" <<'PY'
import sys
p = sys.argv[1]
b = bytearray(open(p, "rb").read())
b[0] = ord("X")
open(p, "wb").write(b)
PY
SNAP_C="$TMP_DIR/snap_c.json"
PION_CACHE_DIR="$CAS" PION_CAS_TRACE=1 "$PIONC" test --write-reach "$SNAP_C" "$WS/app" > /dev/null 2> "$TMP_DIR/tc.err" || fail "corrupt retry"
expect_line "$TMP_DIR/tc.err" "[cas] reachfp=app hit=0" "corrupt entry must miss"
cmp -s "$SNAP1" "$SNAP_C" || fail "snapshot changed after corrupt entry"
cmp -s "$TMP_DIR/entry1.orig" "$ENTRY1" || fail "corrupt entry did not self-heal"

# Truncate the entry.
: > "$ENTRY1"
PION_CACHE_DIR="$CAS" PION_CAS_TRACE=1 "$PIONC" test --write-reach "$SNAP_C" "$WS/app" > /dev/null 2> "$TMP_DIR/tt.err" || fail "truncated retry"
expect_line "$TMP_DIR/tt.err" "[cas] reachfp=app hit=0" "truncated entry must miss"
cmp -s "$TMP_DIR/entry1.orig" "$ENTRY1" || fail "truncated entry did not self-heal"

# Replace the entry with a symlink pointing to a copy of the valid entry.
ln -sf "$TMP_DIR/entry1.orig" "$TMP_DIR/sym_target"
rm -f "$ENTRY1"
ln -s "$TMP_DIR/sym_target" "$ENTRY1"
PION_CACHE_DIR="$CAS" PION_CAS_TRACE=1 "$PIONC" test --write-reach "$SNAP_C" "$WS/app" > /dev/null 2> "$TMP_DIR/ts.err" || fail "symlink retry"
expect_line "$TMP_DIR/ts.err" "[cas] reachfp=app hit=0" "symlink entry must miss"
[ ! -L "$ENTRY1" ] || fail "symlink entry was not replaced with regular file"
cmp -s "$TMP_DIR/entry1.orig" "$ENTRY1" || fail "healed entry differs from original"

echo "=== [4/6] Dependency and test-name edits invalidate the key ==="
cat > "$WS/dep/lib.pion" <<'EOF'
pub fn add_one(x : Int) -> Int { x + 2 }
pub fn keep_two() -> Int { 2 }
EOF
cat > "$WS/app/main_test.pion" <<'EOF'
test "uses add_one" {
  if run() != 43 { panic("bad") }
}

test "uses stable\\path" {
  if stable() != 2 { panic("bad") }
}
EOF
SNAP3="$TMP_DIR/snap3.json"
PION_CACHE_DIR="$CAS" PION_CAS_TRACE=1 "$PIONC" test --write-reach "$SNAP3" "$WS/app" > /dev/null 2> "$TMP_DIR/t3.err" || fail "after dep edit"
expect_line "$TMP_DIR/t3.err" "[cas] reachfp=app hit=0" "dep edit must miss"
[ "$(n_entries)" = "2" ] || fail "expected 2 reachfp entries after dep edit, got $(n_entries)"
python3 -I - "$SNAP1" "$SNAP3" <<'PY' || fail "dep edit fp comparison"
import json, sys
s1 = {t["name"]: t["fp"] for t in json.load(open(sys.argv[1]))["packages"][0]["tests"]}
s3 = {t["name"]: t["fp"] for t in json.load(open(sys.argv[2]))["packages"][0]["tests"]}
assert s1["uses add_one"] != s3["uses add_one"], (s1, s3)
assert s1["uses stable\\path"] == s3["uses stable\\path"], (s1, s3)
PY

sed -i.bak 's/uses add_one/uses add_two/' "$WS/app/main_test.pion" && rm -f "$WS/app/main_test.pion.bak"
PION_CACHE_DIR="$CAS" PION_CAS_TRACE=1 "$PIONC" test --write-reach "$TMP_DIR/snap4.json" "$WS/app" > /dev/null 2> "$TMP_DIR/t4.err" || fail "after rename"
expect_line "$TMP_DIR/t4.err" "[cas] reachfp=app hit=0" "test rename must miss"
[ "$(n_entries)" = "3" ] || fail "expected 3 reachfp entries after test rename, got $(n_entries)"

echo "=== [5/6] cache pack-ci keeps reachfp by default, --drop-reachfp & clear remove it ==="
PION_CACHE_DIR="$CAS" "$PIONC" cache pack-ci --cache-dir "$CAS" --json > "$TMP_DIR/pci1.json" || fail "pack-ci default"
python3 -I - "$TMP_DIR/pci1.json" <<'PY' || fail "pack-ci kept reachfp"
import json, sys
d = json.loads(open(sys.argv[1]).read().splitlines()[-1])
assert "reachfp" not in d["removed_dirs"], d
PY
[ "$(n_entries)" = "3" ] || fail "pack-ci dropped reachfp entries by default"
PION_CACHE_DIR="$CAS" PION_CAS_TRACE=1 "$PIONC" test --write-reach "$TMP_DIR/snap5.json" "$WS/app" > /dev/null 2> "$TMP_DIR/t5.err" || fail "after pack-ci"
expect_line "$TMP_DIR/t5.err" "[cas] reachfp=app hit=1" "reachfp survives pack-ci"

PION_CACHE_DIR="$CAS" "$PIONC" cache pack-ci --cache-dir "$CAS" --drop-reachfp --json > "$TMP_DIR/pci2.json" || fail "pack-ci --drop-reachfp"
python3 -I - "$TMP_DIR/pci2.json" <<'PY' || fail "pack-ci --drop-reachfp report"
import json, sys
d = json.loads(open(sys.argv[1]).read().splitlines()[-1])
assert "reachfp" in d["removed_dirs"], d
PY
[ "$(n_entries)" = "0" ] || fail "--drop-reachfp kept $(n_entries) entries"
PION_CACHE_DIR="$CAS" PION_CAS_TRACE=1 "$PIONC" test --write-reach "$TMP_DIR/snap6.json" "$WS/app" > /dev/null 2> "$TMP_DIR/t6.err" || fail "after --drop-reachfp"
expect_line "$TMP_DIR/t6.err" "[cas] reachfp=app hit=0" "re-run after --drop-reachfp"

printf 'junk\n' > "$CAS/reachfp/not-a-key"
PION_CACHE_DIR="$CAS" "$PIONC" cache clear > /dev/null 2>&1 || fail "cache clear"
[ "$(n_entries)" = "0" ] || fail "cache clear left reachfp files"

echo "=== [6/6] PION_NO_TEST_CACHE=1 without reach flags writes zero reachfp entries ==="
CAS_ZERO="$TMP_DIR/cas_zero"
mkdir -p "$CAS_ZERO"
PION_CACHE_DIR="$CAS_ZERO" PION_NO_TEST_CACHE=1 "$PIONC" test "$WS/app" > /dev/null 2>&1 || fail "no-test-cache run"
[ ! -d "$CAS_ZERO/reachfp" ] || [ -z "$(find "$CAS_ZERO/reachfp" -type f 2>/dev/null)" ] || fail "unexpected reachfp entry written"

echo "reachfp_cache: all checks passed"
