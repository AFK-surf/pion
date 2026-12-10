#!/bin/sh
# End-to-end tests for the CI cache-governance subcommands
# `pionc cache pack-ci` and `pionc cache key` (SPEC.md, "pionc cache"):
#   1. `cache key`: text == JSON `key`; byte-identical under different
#      `ImageVersion`; editing a lockfile changes only `locks_hash`/`key`
#      (never `restore_prefix`); `--locks` order/duplicates do not matter;
#      `--slot`/`--prefix` take effect; bad tokens, a missing lockfile and a
#      missing `--cc` fail closed.
#   2. `cache pack-ci` (default): reaps dead `pins/`, `ssa_tmp/`, `ws_stage/`,
#      `inflight/`, `.pion_ld.*` / `.pion_ws.*` / `*.tmp.*` and the bare git
#      mirrors, keeps `ssa/` / `testbin/` / `bin/`, user files and symlink
#      targets; the next native build (`--offline`, no bare repo left) and the
#      next Wasm32 build are 100% CAS hits.
#   3. `--drop-ssa` / `--drop-testbin` / `--drop-bin` remove those buckets and
#      their `index.tsv` rows; `--max-mb 0` LRU-evicts every unpinned row while
#      a live peer's pinned key survives every drop.
#   4. `--locks` keeps checkouts referenced by the lockfiles (40-hex SHA-1 and
#      64-hex SHA-256 revs, `pion.toml` + sibling `pion.lock`), closed over
#      the manifests of cached checkouts — monorepo `subdir`s, a diamond that
#      reaches a second package of an already-kept commit, in-repo `path`
#      deps — and prunes the rest; a missing or empty lockfile list fails
#      closed before anything is removed.
#   5. `--drop-ssa` keeps `ssa/*.syms`, so a `--profile` build still hits;
#      a unit missed for a lost sidecar reports `profile_syms_missing`;
#      `--used-since` keeps the rows used since then (a plain and a profiled
#      rebuild hit 100%) and drops the rest.
#
# Usage: sh tests/e2e/cache_pack_ci_and_key/run_e2e.sh <pionc>
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  *) PIONC="$(CDPATH= cd -- "$(dirname -- "$PIONC")" && pwd)/$(basename -- "$PIONC")" ;;
esac

TMP_DIR="$(mktemp -d)"
HOLDER_PID=""
cleanup() {
  if [ -n "$HOLDER_PID" ]; then
    kill "$HOLDER_PID" 2>/dev/null || true
    wait "$HOLDER_PID" 2>/dev/null || true
  fi
  chmod -R u+w "$TMP_DIR" 2>/dev/null || true
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

fail() {
  echo "FAIL (cache_pack_ci_and_key): $*" >&2
  exit 1
}

jget() { # jget <json> <python expr over d>
  printf '%s' "$1" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1]))' "$2"
}

jassert() { # jassert <json> <python expr over d> <what>
  printf '%s' "$1" | python3 -c '
import json, sys
d = json.load(sys.stdin)
if not eval(sys.argv[1]):
    sys.exit("assertion failed: %s\n%s" % (sys.argv[1], json.dumps(d)))
' "$2" || fail "$3"
}

no_miss() { # no_miss <trace output> <what>
  if printf '%s\n' "$1" | grep -q ' MISS '; then
    printf '%s\n' "$1" >&2
    fail "$2: expected 100% CAS hits"
  fi
  printf '%s\n' "$1" | grep -q ' HIT ' || fail "$2: no CAS HIT lines in trace"
}

echo "=== E2E: cache_pack_ci_and_key ==="

G="git -c user.name=t -c user.email=t@example.com -c init.defaultBranch=main -c commit.gpgsign=false"

# --- a git library + an app that depends on it (40-hex SHA-1 rev) ------------
W="$TMP_DIR/w"
mkdir -p "$W/src/mylib/src" "$W/app"
printf '[package]\nname = "mylib"\nversion = "1.0.0"\n' > "$W/src/mylib/pion.toml"
printf 'pub fn answer() -> Int {\n  41\n}\n' > "$W/src/mylib/src/lib.pion"
(cd "$W/src/mylib" && $G init -q && $G add -A && $G commit -q -m v1)
V1="$(git -C "$W/src/mylib" rev-parse HEAD)"
git clone -q --bare "$W/src/mylib" "$W/mylib.git"
printf '[package]\nname = "app"\nversion = "0.1.0"\n\n[dependencies]\nmylib = { git = "file://%s/mylib.git", rev = "%s" }\n' "$W" "$V1" > "$W/app/pion.toml"
printf 'import "mylib"\n\nfn main(w : World) -> Unit {\n  io_println(w, (mylib::answer() + 1).to_string())\n}\n' > "$W/app/main.pion"
printf 'import "mylib"\n\n///|\ntest "answer" {\n  debug_assert(mylib::answer() == 41, "answer")\n}\n' > "$W/app/app_test.pion"
mkdir -p "$W/wasm"
printf '[package]\nname = "wz"\nversion = "0.1.0"\n' > "$W/wasm/pion.toml"
printf 'fn main(w : World) -> Unit {\n  io_println(w, "wasm ok")\n}\n' > "$W/wasm/main.pion"

# ============================================================================
# 1. pionc cache key
# ============================================================================
printf 'lock-a\n' > "$W/a.lock"
printf 'lock-b\n' > "$W/b.lock"
cd "$W"
K_TXT="$(ImageVersion=20240101.1 "$PIONC" cache key --locks a.lock)"
K_TXT2="$(ImageVersion=20991231.9 "$PIONC" cache key --locks a.lock)"
[ "$K_TXT" = "$K_TXT2" ] || fail "cache key depends on ImageVersion: $K_TXT vs $K_TXT2"
KJ1="$(ImageVersion=20240101.1 "$PIONC" cache key --json --locks a.lock)"
KJ2="$(ImageVersion=20991231.9 ImageOS=other "$PIONC" cache key --json --locks a.lock)"
[ "$KJ1" = "$KJ2" ] || fail "cache key --json depends on ImageVersion: $KJ1 vs $KJ2"
echo "cache key -> $KJ1"
jassert "$KJ1" 'd["ok"] is True and d["key"] == "'"$K_TXT"'"' "text key == JSON key"
jassert "$KJ1" 'd["os_arch"] in ("linux-x64","linux-arm64","linux-riscv64","darwin-arm64","darwin-x64","win32-x64","win32-arm64")' "os_arch enum"
jassert "$KJ1" 'all(len(d[k]) == 16 and all(c in "0123456789abcdef" for c in d[k]) for k in ("pion_id","cc_abi","locks_hash"))' "16-hex ids"
jassert "$KJ1" 'd["key"] == "pion-cas-v1-default-%s-%s-%s-%s" % (d["os_arch"], d["pion_id"], d["cc_abi"], d["locks_hash"])' "key layout"
jassert "$KJ1" 'd["restore_prefix"] == d["key"][:-len(d["locks_hash"])] and d["restore_prefix"].endswith("-")' "restore_prefix layout"
KN="$("$PIONC" cache key --json)"
jassert "$KN" 'd["locks_hash"] == "none" and d["key"].endswith("-none")' "no --locks -> none"
# Order and duplicates of --locks do not matter; content does.
KAB="$("$PIONC" cache key --json --locks a.lock,b.lock)"
KBA="$("$PIONC" cache key --json --locks=b.lock,./a.lock,b.lock)"
[ "$KAB" = "$KBA" ] || fail "--locks order/duplicates changed the key: $KAB vs $KBA"
printf 'lock-a v2\n' > "$W/a.lock"
KJ3="$("$PIONC" cache key --json --locks a.lock)"
R1="$(jget "$KJ1" 'd["restore_prefix"]')"
jassert "$KJ3" 'd["restore_prefix"] == "'"$R1"'"' "lock edit keeps restore_prefix"
jassert "$KJ3" 'd["locks_hash"] != "'"$(jget "$KJ1" 'd["locks_hash"]')"'" and d["key"] != "'"$K_TXT"'"' "lock edit changes locks_hash/key"
jassert "$KJ3" 'd["pion_id"] == "'"$(jget "$KJ1" 'd["pion_id"]')"'" and d["cc_abi"] == "'"$(jget "$KJ1" 'd["cc_abi"]')"'"' "lock edit keeps pion_id/cc_abi"
KS="$("$PIONC" cache key --json --slot linux-test --prefix my.cache_v2 --locks a.lock)"
jassert "$KS" 'd["key"].startswith("my.cache_v2-linux-test-") and d["restore_prefix"].startswith("my.cache_v2-linux-test-")' "--slot/--prefix applied"
for bad in '--slot=a b' '--slot=' '--prefix=x/y' '--prefix=a$b'; do
  set +e
  OUT="$("$PIONC" cache key --json "$bad")"
  RC=$?
  set -e
  [ "$RC" -ne 0 ] || fail "cache key accepted $bad"
  jassert "$OUT" 'd["ok"] is False and "invalid" in d["error"]' "cache key rejects $bad"
done
set +e
OUT="$("$PIONC" cache key --json --locks a.lock,missing.lock)"
RC=$?
set -e
[ "$RC" -ne 0 ] || fail "cache key with a missing lockfile exited 0"
jassert "$OUT" 'd["ok"] is False and "missing.lock" in d["error"]' "missing lockfile fails closed"
set +e
OUT="$("$PIONC" cache key --json --locks "")"
RC=$?
set -e
[ "$RC" -ne 0 ] || fail "cache key --locks '' exited 0"
jassert "$OUT" 'd["ok"] is False and "--locks" in d["error"]' "empty --locks fails closed (key)"
set +e
OUT="$("$PIONC" cache key --json --cc "$W/no-such-cc")"
RC=$?
set -e
[ "$RC" -ne 0 ] || fail "cache key with a missing --cc exited 0"
jassert "$OUT" 'd["ok"] is False and "no-such-cc" in d["error"]' "missing --cc fails closed"
CC_ABS="$(command -v "${CC:-cc}" || true)"
if [ -n "$CC_ABS" ]; then
  OUT="$("$PIONC" cache key --json --cc "$CC_ABS")"
  jassert "$OUT" 'd["ok"] is True and len(d["cc_abi"]) == 16' "--cc <abs path>"
fi
set +e
OUT="$("$PIONC" cache bogus --json)"
RC=$?
set -e
[ "$RC" -ne 0 ] || fail "unknown cache subcommand exited 0"
jassert "$OUT" '"pack-ci" in d["error"] and "key" in d["error"]' "unknown subcommand lists pack-ci|key"
echo "[PASS] cache key"

# ============================================================================
# 2. pionc cache pack-ci (default)
# ============================================================================
CAS="$TMP_DIR/cas"
export PION_CACHE_DIR="$CAS"
OUT="$("$PIONC" run "$W/app")"
[ "$OUT" = "42" ] || fail "app run: $OUT"
"$PIONC" test --json "$W/app" | grep -q '"failed":0' || fail "app test"
"$PIONC" build --target wasm32 -o "$TMP_DIR/w.wasm" "$W/wasm" > /dev/null
ls "$CAS/ssa/"*.ssa > /dev/null 2>&1 || fail "wasm32 build left no ssa/ entries"
[ -d "$CAS/testbin" ] && [ -d "$CAS/testmeta" ] && [ -d "$CAS/bin" ] || fail "buckets not populated"
GIT="$CAS/git"
[ -d "$GIT/checkouts/$V1" ] || fail "checkout $V1 missing"
ls -d "$GIT/repos-v2/"*.git > /dev/null 2>&1 || fail "bare mirror missing"
SSA_N="$(ls "$CAS/ssa" | wc -l | tr -d ' ')"
TBIN_N="$(ls "$CAS/testbin" | wc -l | tr -d ' ')"

# Crash leftovers / transient state.
mkdir -p "$CAS/pins" "$CAS/ssa_tmp/.pion_ws.99999.7" "$CAS/ws_stage/.pion_ws.99999.8" "$CAS/.pion_ld.99999.3" "$CAS/obj/.pion_ld.99999.4" "$CAS/inflight"
printf 'dead\n' > "$CAS/pins/99999_1_1.pin"
: > "$CAS/pins/99999_1_1.pin.lock"
: > "$CAS/ssa_tmp/.pion_ws.99999.7/.lock"
printf 'x' > "$CAS/ssa_tmp/.pion_ws.99999.7/a.ssa"
: > "$CAS/ws_stage/.pion_ws.99999.8/.lock"
printf 'x' > "$CAS/ws_stage/.pion_ws.99999.8/src.pion"
printf 'x' > "$CAS/.pion_ld.99999.3/app"
printf 'x' > "$CAS/obj/.pion_ld.99999.4/a.o"
printf 'x' > "$CAS/obj/abc.o.tmp.99999"
printf 'x' > "$CAS/index.tsv.tmp.99999"
mkdir -p "$CAS/ssa/.pion_ld.99999.5"
printf 'x' > "$CAS/ssa/.pion_ld.99999.5/w.ssa"
printf 'x' > "$CAS/ssa/abc.ssa.tmp.99999"
: > "$CAS/inflight/sf_0000000000000000000000000000000000000000000000000000000000000000.lock"
mkdir -p "$GIT/trash/.pion_ws.99999.9/checkouts_dead"
printf 'x' > "$GIT/trash/.pion_ws.99999.9/checkouts_dead/f"
: > "$GIT/trash/.pion_ws.99999.9/.lock"
# User files and symlinks are never touched.
printf 'keep me\n' > "$CAS/user_note.txt"
mkdir -p "$CAS/userdir" "$TMP_DIR/outside"
printf 'keep\n' > "$CAS/userdir/keep.txt"
printf 'outside\n' > "$TMP_DIR/outside/target.txt"
ln -s "$TMP_DIR/outside/target.txt" "$CAS/obj/zz_link.o.tmp.1"

OUT="$("$PIONC" cache pack-ci --json)"
echo "pack-ci (default) -> $OUT"
jassert "$OUT" 'd["ok"] is True and d["action"] == "pack-ci"' "pack-ci ok"
jassert "$OUT" 'd["cache_dir"] == "'"$CAS"'" and d["git_dir"].endswith("/cas/git")' "pack-ci dirs"
jassert "$OUT" 'd["after_bytes"] < d["before_bytes"] and d["removed_files"] > 0' "pack-ci shrinks"
jassert "$OUT" 'all(x in d["removed_dirs"] for x in ("pins","ssa_tmp","ws_stage","inflight","git/repos-v2","git/trash"))' "removed_dirs"
jassert "$OUT" 'not any(x in d["removed_dirs"] for x in ("ssa","testbin","testmeta","bin"))' "reusable buckets kept"
jassert "$OUT" 'd["evicted_entries"] == 0 and d["max_mb"] is None and d["kept_git_revs"] == 1 and d["pruned_git_revs"] == 0' "pack-ci counters"
for p in pins ssa_tmp ws_stage inflight .pion_ld.99999.3 obj/.pion_ld.99999.4 obj/abc.o.tmp.99999 index.tsv.tmp.99999 ssa/.pion_ld.99999.5 ssa/abc.ssa.tmp.99999; do
  [ ! -e "$CAS/$p" ] || fail "pack-ci left $p"
done
[ ! -e "$GIT/trash/.pion_ws.99999.9" ] || fail "pack-ci left the stale git trash stage"
if ls -d "$GIT/repos-v2/"*.git > /dev/null 2>&1; then fail "pack-ci kept a bare mirror"; fi
[ "$(ls "$CAS/ssa" | wc -l | tr -d ' ')" = "$SSA_N" ] || fail "default pack-ci touched ssa/"
[ "$(ls "$CAS/testbin" | wc -l | tr -d ' ')" = "$TBIN_N" ] || fail "default pack-ci touched testbin/"
[ -d "$GIT/checkouts/$V1" ] && [ -f "$GIT/checkouts/$V1.ro" ] || fail "pack-ci dropped the checkout"
[ "$(cat "$CAS/user_note.txt")" = "keep me" ] && [ -f "$CAS/userdir/keep.txt" ] || fail "pack-ci touched user files"
[ -L "$CAS/obj/zz_link.o.tmp.1" ] && [ "$(cat "$TMP_DIR/outside/target.txt")" = "outside" ] || fail "pack-ci touched a symlink or its target"
rm -f "$CAS/obj/zz_link.o.tmp.1"
# Index consistency: nothing to evict or re-size afterwards.
PR="$("$PIONC" cache prune --json)"
jassert "$PR" 'd["evicted"] == 0 and d["before_bytes"] == d["after_bytes"]' "index consistent after pack-ci"
# Idempotent.
OUT2="$("$PIONC" cache pack-ci --json)"
jassert "$OUT2" 'd["ok"] is True and d["removed_files"] == 0 and d["removed_dirs"] == []' "pack-ci idempotent"
TXT="$("$PIONC" cache pack-ci)"
printf '%s\n' "$TXT" | grep -q '^pack-ci: ' || fail "text summary: $TXT"

# The next native build needs no bare repo (offline) and hits 100%; so does Wasm32.
TR="$(PION_CAS_TRACE=1 "$PIONC" run --offline "$W/app" 2>&1)"
printf '%s\n' "$TR" | grep -qx '42' || fail "offline run after pack-ci: $TR"
no_miss "$TR" "native rebuild after pack-ci"
TR="$(PION_CAS_TRACE=1 "$PIONC" build --target wasm32 -o "$TMP_DIR/w2.wasm" "$W/wasm" 2>&1)"
no_miss "$TR" "wasm32 rebuild after pack-ci"
cmp -s "$TMP_DIR/w.wasm" "$TMP_DIR/w2.wasm" || fail "wasm32 output changed after pack-ci"
TR="$(PION_CAS_TRACE=1 "$PIONC" test --offline "$W/app" 2>&1)"
printf '%s\n' "$TR" | grep -q 'testmeta.*HIT\|HIT.*testmeta' || { printf '%s\n' "$TR" >&2; fail "test rerun after pack-ci missed testmeta"; }
echo "[PASS] pack-ci default"

# ============================================================================
# 3. --drop-ssa / --drop-testbin / --drop-bin / --max-mb, live pins respected
# ============================================================================
idx_keys() {
  python3 - "$CAS/index.tsv" <<'PY'
import sys
for line in open(sys.argv[1]).read().splitlines():
    if line.strip():
        print(line.split("\t")[0])
PY
}
idx_keys | grep -q '^testbin:' || fail "no testbin rows before --drop-testbin"
OUT="$("$PIONC" cache pack-ci --json --drop-ssa --drop-testbin --drop-bin)"
echo "pack-ci --drop-* -> $OUT"
jassert "$OUT" 'all(x in d["removed_dirs"] for x in ("ssa","testbin","testmeta","bin")) and d["dropped_index_rows"] > 0' "drop flags"
for b in ssa testbin testmeta bin; do
  [ ! -e "$CAS/$b" ] || fail "--drop-* left $b/"
done
if idx_keys | grep -q '^testbin:\|^testmeta:\|^nativebin:\|^wasmbin:'; then fail "index still lists dropped buckets"; fi
PR="$("$PIONC" cache prune --json)"
jassert "$PR" 'd["evicted"] == 0 and d["before_bytes"] == d["after_bytes"]' "index consistent after --drop-*"
"$PIONC" test --json --offline "$W/app" | grep -q '"failed":0' || fail "test after --drop-testbin"
OUT="$("$PIONC" run --offline "$W/app")"
[ "$OUT" = "42" ] || fail "run after --drop-bin: $OUT"

# A live peer session pins one key: --max-mb 0 and --drop-bin must keep it.
OUT="$("$PIONC" run "$W/wasm")"
[ "$OUT" = "wasm ok" ] || fail "native run of the second program: $OUT"
[ "$(idx_keys | grep -c '^nativebin:')" -ge 2 ] || fail "expected two nativebin rows"
BIN_KEY="$(idx_keys | grep '^nativebin:' | head -1)"
[ -n "$BIN_KEY" ] || fail "no nativebin row to pin"
BIN_FILE="${BIN_KEY#nativebin:}"
mkdir -p "$CAS/pins"
printf '%s\n' "$BIN_KEY" > "$CAS/pins/424242_1_1.pin"
mkfifo "$TMP_DIR/ready" "$TMP_DIR/release"
python3 - "$CAS/pins/424242_1_1.pin.lock" "$TMP_DIR/ready" "$TMP_DIR/release" <<'PY' &
import fcntl, sys
f = open(sys.argv[1], "a+")
fcntl.flock(f, fcntl.LOCK_EX)
open(sys.argv[2], "w").write("ready\n")
open(sys.argv[3]).read()
PY
HOLDER_PID=$!
read -r _ < "$TMP_DIR/ready"
# Tiny unpinned rows (1 B and 0 B) must not survive --max-mb 0.
H1="$(printf '%064d' 11)"
H0="$(printf '%064d' 22)"
mkdir -p "$CAS/usig"
printf 'x' > "$CAS/usig/$H1.fsum"
: > "$CAS/usig/$H0.sig"
NOWMS="$(python3 -c 'import time; print(int(time.time()*1000))')"
printf 'fsum:%s\t1\t%s\nusig:%s\t0\t%s\n' "$H1" "$NOWMS" "$H0" "$NOWMS" >> "$CAS/index.tsv"
OUT="$("$PIONC" cache pack-ci --json --drop-bin --max-mb 0)"
echo "pack-ci --drop-bin --max-mb 0 (live pin) -> $OUT"
jassert "$OUT" 'd["max_mb"] == 0 and d["evicted_entries"] > 0 and d["removed_files"] >= d["evicted_entries"]' "--max-mb 0 evicts (counted in removed_files)"
jassert "$OUT" '"bin" in d["removed_dirs"]' "--drop-bin with a pinned survivor still reports bin"
[ -f "$CAS/bin/$BIN_FILE" ] || fail "pinned binary removed by pack-ci"
[ ! -e "$CAS/usig/$H1.fsum" ] && [ ! -e "$CAS/usig/$H0.sig" ] || fail "--max-mb 0 kept a tiny unpinned row's file"
REMAIN="$(idx_keys)"
[ "$REMAIN" = "$BIN_KEY" ] || fail "index after --max-mb 0 should hold only the pinned key, got: $REMAIN"
[ -f "$CAS/pins/424242_1_1.pin.lock" ] || fail "live pin lock removed"
echo release > "$TMP_DIR/release"
wait "$HOLDER_PID" || true
HOLDER_PID=""
OUT="$("$PIONC" cache pack-ci --json --max-mb 0)"
jassert "$OUT" 'd["evicted_entries"] == 1 and "pins" in d["removed_dirs"] and d["index_bytes"] == 0' "unpinned after the peer exits"
OUT="$("$PIONC" run --offline "$W/app")"
[ "$OUT" = "42" ] || fail "run after --max-mb 0: $OUT"
for bad in '--max-mb=-1' '--max-mb=x' '--bogus' '--locks='; do
  set +e
  OUT="$("$PIONC" cache pack-ci --json "$bad")"
  RC=$?
  set -e
  [ "$RC" -ne 0 ] || fail "pack-ci accepted $bad"
  jassert "$OUT" 'd["ok"] is False' "pack-ci rejects $bad"
done
echo "[PASS] pack-ci drop flags / max-mb / live pin"

# ============================================================================
# 4. --locks: keep referenced checkouts (SHA-1 + SHA-256 revs), prune the rest
# ============================================================================
K64="$(printf 'k64' | sha256sum 2>/dev/null | cut -c1-64 || true)"
[ -n "$K64" ] || K64="$(printf 'k64' | shasum -a 256 | cut -c1-64)"
U64="$(printf 'u64' | sha256sum 2>/dev/null | cut -c1-64 || true)"
[ -n "$U64" ] || U64="$(printf 'u64' | shasum -a 256 | cut -c1-64)"
U40="$(printf '%040d' 7)"
T64="$(printf 't64' | sha256sum 2>/dev/null | cut -c1-64 || true)"
[ -n "$T64" ] || T64="$(printf 't64' | shasum -a 256 | cut -c1-64)"
mk_co() { # mk_co <kind> <rev>
  mkdir -p "$GIT/$1/$2/src"
  printf 'pub fn f() -> Int {\n  1\n}\n' > "$GIT/$1/$2/src/lib.pion"
  printf '1\n' > "$GIT/$1/$2.ro"
  printf '1\n' > "$GIT/$1/$2.used"
}
mk_co checkouts "$K64"
mk_co checkouts "$U40"
mk_co sparse "$U64"
mk_co checkouts "$T64"
# K64's own manifest pins T64 (transitive closure over cached checkouts).
printf '[package]\nname = "k"\nversion = "0.1.0"\n\n[dependencies]\nt = { git = "https://example.invalid/t.git", rev = "%s" }\n' "$T64" > "$GIT/checkouts/$K64/pion.toml"
mkdir -p "$W/other"
printf '# pion.lock\nversion = 1\n\n[[package]]\nname = "k"\ngit = "https://example.invalid/k.git"\nref = "rev:%s"\nrev = "%s"\nsubdir = ""\n' "$K64" "$K64" > "$W/other/pion.lock"

set +e
OUT="$("$PIONC" cache pack-ci --json --locks "$W/app/pion.lock,$W/nope/pion.lock")"
RC=$?
set -e
[ "$RC" -ne 0 ] || fail "pack-ci with a missing lockfile exited 0"
jassert "$OUT" 'd["ok"] is False and "nope/pion.lock" in d["error"]' "missing lockfile fails closed"
[ -d "$GIT/checkouts/$U40" ] && [ -d "$GIT/sparse/$U64" ] || fail "a failed --locks run removed checkouts"

# A pion.toml input contributes its sibling pion.lock (the app's V1).
OUT="$("$PIONC" cache pack-ci --json --locks "$W/app/pion.toml,$W/other/pion.lock")"
echo "pack-ci --locks -> $OUT"
jassert "$OUT" 'd["ok"] is True and d["kept_git_revs"] == 3 and d["pruned_git_revs"] == 2' "--locks counters"
jassert "$OUT" '"git/checkouts" in d["removed_dirs"] and "git/sparse" in d["removed_dirs"]' "--locks removed_dirs"
for r in "$V1" "$K64" "$T64"; do
  [ -d "$GIT/checkouts/$r" ] && [ -f "$GIT/checkouts/$r.ro" ] || fail "--locks pruned referenced rev $r"
done
[ ! -e "$GIT/checkouts/$U40" ] && [ ! -e "$GIT/checkouts/$U40.ro" ] && [ ! -e "$GIT/checkouts/$U40.used" ] || fail "--locks kept unreferenced SHA-1 rev"
[ ! -e "$GIT/sparse/$U64" ] && [ ! -e "$GIT/sparse/$U64.ro" ] || fail "--locks kept unreferenced SHA-256 rev"
# Only the app lock now: K64 and T64 go, V1 stays; the build still works offline.
OUT="$("$PIONC" cache pack-ci --json --locks="$W/app/pion.lock")"
jassert "$OUT" 'd["kept_git_revs"] == 1 and d["pruned_git_revs"] == 2' "--locks app only"
[ -d "$GIT/checkouts/$V1" ] || fail "--locks pruned the app's rev"
TR="$(PION_CAS_TRACE=1 "$PIONC" run --offline "$W/app" 2>&1)"
printf '%s\n' "$TR" | grep -qx '42' || fail "offline run after --locks: $TR"
no_miss "$TR" "native rebuild after --locks"
# Monorepo diamond: the lock pins (M, pkg_a); pkg_a needs Y; Y's root needs
# (M, pkg_b) — the same commit as M, another package — which needs Z; pkg_a's
# in-repo path dep ../pkg_c needs P. All of M, Y, Z, P must be kept.
hex40() { printf '%s' "$1" | python3 -c 'import hashlib,sys; print(hashlib.sha1(sys.stdin.buffer.read()).hexdigest())'; }
hex64() { printf '%s' "$1" | python3 -c 'import hashlib,sys; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())'; }
M="$(hex40 mono)"; Y="$(hex64 yy)"; Z="$(hex40 zz)"; PP="$(hex64 pp)"; X="$(hex40 unref)"
for r in "$M" "$Y" "$Z" "$PP" "$X"; do mk_co checkouts "$r"; done
mkdir -p "$GIT/checkouts/$M/pkg_a" "$GIT/checkouts/$M/pkg_b" "$GIT/checkouts/$M/pkg_c"
printf '[package]\nname = "pkg_a"\nversion = "0.1.0"\n\n[dependencies]\ny = { git = "https://example.invalid/y.git", rev = "%s" }\nc = { path = "../pkg_c" }\n' "$Y" > "$GIT/checkouts/$M/pkg_a/pion.toml"
printf '[package]\nname = "y"\nversion = "0.1.0"\n\n[dependencies]\nb = { git = "https://example.invalid/mono.git", rev = "%s", subdir = "pkg_b" }\n' "$M" > "$GIT/checkouts/$Y/pion.toml"
printf '[package]\nname = "pkg_b"\nversion = "0.1.0"\n\n[dependencies]\nz = { git = "https://example.invalid/z.git", rev = "%s" }\n' "$Z" > "$GIT/checkouts/$M/pkg_b/pion.toml"
printf '[package]\nname = "pkg_c"\nversion = "0.1.0"\n\n[dependencies]\np = { git = "https://example.invalid/p.git", rev = "%s" }\n' "$PP" > "$GIT/checkouts/$M/pkg_c/pion.toml"
mkdir -p "$W/mono"
printf '# pion.lock\nversion = 1\n\n[[package]]\nname = "pkg_a"\ngit = "https://example.invalid/mono.git"\nref = "rev:%s"\nrev = "%s"\nsubdir = "pkg_a"\n' "$M" "$M" > "$W/mono/pion.lock"
OUT="$("$PIONC" cache pack-ci --json --locks "$W/mono/pion.lock,$W/app/pion.lock")"
echo "pack-ci --locks (monorepo diamond) -> $OUT"
jassert "$OUT" 'd["kept_git_revs"] == 5 and d["pruned_git_revs"] == 1 and d["removed_files"] >= 1' "--locks diamond counters"
for r in "$M" "$Y" "$Z" "$PP" "$V1"; do
  [ -d "$GIT/checkouts/$r" ] || fail "--locks diamond pruned $r"
done
[ ! -e "$GIT/checkouts/$X" ] || fail "--locks diamond kept the unreferenced rev"
for r in "$M" "$Y" "$Z" "$PP"; do
  rm -rf "$GIT/checkouts/$r" "$GIT/checkouts/$r.ro" "$GIT/checkouts/$r.used"
done
set +e
OUT="$("$PIONC" cache pack-ci --json --locks "")"
RC=$?
set -e
[ "$RC" -ne 0 ] || fail "pack-ci --locks '' exited 0"
jassert "$OUT" 'd["ok"] is False and "--locks" in d["error"]' "empty --locks fails closed (pack-ci)"

# --cache-dir / --git-dir point elsewhere explicitly.
CAS2="$TMP_DIR/cas2"
mkdir -p "$CAS2/ssa_tmp/.pion_ws.1.1" "$TMP_DIR/git2/repos-v2/$(printf '%064d' 1).git"
: > "$CAS2/ssa_tmp/.pion_ws.1.1/.lock"
printf 'ref: refs/heads/main\n' > "$TMP_DIR/git2/repos-v2/$(printf '%064d' 1).git/HEAD"
OUT="$(PION_CACHE_DIR="$TMP_DIR/elsewhere" "$PIONC" cache pack-ci --json --cache-dir "$CAS2" --git-dir "$TMP_DIR/git2")"
jassert "$OUT" 'd["cache_dir"] == "'"$CAS2"'" and d["git_dir"].endswith("/git2") and "ssa_tmp" in d["removed_dirs"] and "git/repos-v2" in d["removed_dirs"]' "--cache-dir/--git-dir"
[ ! -e "$TMP_DIR/git2/repos-v2/$(printf '%064d' 1).git" ] || fail "--git-dir bare mirror kept"
[ ! -e "$TMP_DIR/elsewhere" ] || fail "pack-ci touched \$PION_CACHE_DIR despite --cache-dir"
echo "[PASS] pack-ci --locks"

# ============================================================================
# 5. `--drop-ssa` keeps the `.syms` sidecars `--profile` builds need, a unit
#    skipped for a missing sidecar says so (`--diag-compile`
#    `profile_syms_missing`), and `--used-since` keeps exactly the working set
# ============================================================================
CAS5="$TMP_DIR/cas5"
P5="$TMP_DIR/p5"
mkdir -p "$P5/liba/src" "$P5/app/src" "$P5/other/src"
printf '[package]\nname = "liba"\nversion = "0.1.0"\n' > "$P5/liba/pion.toml"
printf 'pub fn a(n : Int) -> Int {\n  n * 2\n}\n' > "$P5/liba/src/lib.pion"
printf '[package]\nname = "app5"\nversion = "0.1.0"\n\n[dependencies]\nliba = { path = "../liba" }\n' > "$P5/app/pion.toml"
printf 'import "liba"\n\npub fn main(world : World) -> Int {\n  io_println(world, liba::a(21).to_string())\n  0\n}\n' > "$P5/app/src/main.pion"
printf '[package]\nname = "other5"\nversion = "0.1.0"\n\n[dependencies]\nliba = { path = "../liba" }\n' > "$P5/other/pion.toml"
printf 'import "liba"\n\npub fn main(world : World) -> Int {\n  io_println(world, liba::a(4).to_string())\n  0\n}\n' > "$P5/other/src/main.pion"
cas_hm() { # cas_hm <diag.json> -> "hit miss syms_missing"
  python3 -c 'import json, sys; c = json.load(open(sys.argv[1]))["cas"]; print(c["hit"], c["miss"], c["miss_reasons"].get("profile_syms_missing", 0))' "$1"
}
prof_build() { # prof_build <diag.json>
  PION_CACHE_DIR="$CAS5" "$PIONC" build --release --profile=alloc --diag-compile="$1" -o "$TMP_DIR/p5bin" "$P5/app" > /dev/null
}
# (PION_KEEP_NATIVE_SSA=1 persists each unit's `.ssa` next to its `.syms`. Never as
# a prefix of the shell function call: macOS `/bin/sh` (bash in POSIX mode) keeps
# such an assignment exported after the function returns.)
PION_KEEP_NATIVE_SSA=1 PION_CACHE_DIR="$CAS5" "$PIONC" build --release --profile=alloc --diag-compile="$TMP_DIR/d5a.json" -o "$TMP_DIR/p5bin" "$P5/app" > /dev/null
set -- $(cas_hm "$TMP_DIR/d5a.json")
[ "$1" = 0 ] && [ "$2" = 2 ] || fail "cold --profile build: expected 0 hit / 2 miss, got $*"
ls "$CAS5/ssa" | grep -q '\.ssa$' || fail "no ssa/*.ssa to drop"
OUT="$(PION_CACHE_DIR="$CAS5" "$PIONC" cache pack-ci --json --drop-ssa)"
echo "pack-ci --drop-ssa (profiled CAS) -> $OUT"
if ls "$CAS5/ssa" | grep -qv '\.syms$'; then fail "--drop-ssa left non-.syms files: $(ls "$CAS5/ssa")"; fi
[ "$(ls "$CAS5/ssa" | grep -c '\.syms$')" = 2 ] || fail "--drop-ssa removed .syms sidecars: $(ls "$CAS5/ssa" 2>&1)"
PR="$(PION_CACHE_DIR="$CAS5" "$PIONC" cache prune --json)"
jassert "$PR" 'd["evicted"] == 0 and d["before_bytes"] == d["after_bytes"]' "index consistent after --drop-ssa kept .syms"
prof_build "$TMP_DIR/d5b.json"
set -- $(cas_hm "$TMP_DIR/d5b.json")
[ "$1" = 2 ] && [ "$2" = 0 ] || fail "--profile build after --drop-ssa: expected 2 hit / 0 miss, got $*"
# A sidecar lost anyway (older pack, manual cleanup): the miss names its reason.
rm -f "$CAS5"/ssa/*.syms
TR5="$(PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS5" "$PIONC" build --release --profile=alloc --diag-compile="$TMP_DIR/d5c.json" -o "$TMP_DIR/p5bin" "$P5/app" 2>&1 >/dev/null)"
set -- $(cas_hm "$TMP_DIR/d5c.json")
[ "$2" = 2 ] && [ "$3" = 2 ] || fail "missing .syms: expected 2 misses with reason profile_syms_missing, got $*"
printf '%s\n' "$TR5" | grep -q 'MISS key=.* reason=profile_syms_missing' || fail "CAS trace lacks reason=profile_syms_missing: $TR5"
# A package whose SSA exceeds the 4 MiB split threshold is cached as an
# `obj/<key>.objs` chunk manifest: its lost sidecar is named the same way.
mkdir -p "$P5/hlib/src" "$P5/happ/src"
printf '[package]\nname = "hlib"\nversion = "0.1.0"\n' > "$P5/hlib/pion.toml"
python3 -c '
for i in range(2500):
    body = "\n".join("  s = s * %d + (s >> %d) + %d" % (i + j + 3, j % 7 + 1, j) for j in range(12))
    print("pub fn f%d(x : Int) -> Int {\n  let mut s = x\n%s\n  s\n}\n" % (i, body))
' > "$P5/hlib/src/lib.pion"
printf '[package]\nname = "happ"\nversion = "0.1.0"\n\n[dependencies]\nhlib = { path = "../hlib" }\n' > "$P5/happ/pion.toml"
printf 'import "hlib"\n\npub fn main(world : World) -> Int {\n  io_println(world, hlib::f7(3).to_string())\n  0\n}\n' > "$P5/happ/src/main.pion"
PION_CACHE_DIR="$CAS5" "$PIONC" build --release --profile=alloc -o "$TMP_DIR/hbin" "$P5/happ" > /dev/null
ls "$CAS5/obj" | grep -q '\.objs$' || fail "hlib was not cached as a chunk manifest (split)"
rm -f "$CAS5"/ssa/*.syms
TRH="$(PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS5" "$PIONC" build --release --profile=alloc --diag-compile="$TMP_DIR/d5h.json" -o "$TMP_DIR/hbin" "$P5/happ" 2>&1 >/dev/null)"
set -- $(cas_hm "$TMP_DIR/d5h.json")
[ "$2" = 2 ] && [ "$3" = 2 ] || fail "split package without .syms: expected 2 misses with reason profile_syms_missing, got $*"
printf '%s\n' "$TRH" | grep -q 'pkg=hlib MISS key=.* reason=profile_syms_missing' || fail "split package MISS lacks the reason: $TRH"
echo "[PASS] pack-ci --drop-ssa keeps .syms; profile_syms_missing reason"

# --used-since: other5 ran before the cut, app5 (plain + --profile) after it.
PION_CACHE_DIR="$CAS5" "$PIONC" build --release -o "$TMP_DIR/o5bin" "$P5/other" > /dev/null
# Age every row as if an earlier job had used it (no sleeping across a second).
python3 - "$CAS5/index.tsv" <<'PY'
import sys
p = sys.argv[1]
rows = [l.split("\t") for l in open(p).read().splitlines() if l.strip()]
open(p, "w").write("".join("%s\t%s\t1000\n" % (r[0], r[1]) for r in rows))
PY
CUT="$(date +%s)"
PION_CACHE_DIR="$CAS5" "$PIONC" build --release -o "$TMP_DIR/p5plain" "$P5/app" > /dev/null
prof_build "$TMP_DIR/d5d.json"
OUT="$(PION_CACHE_DIR="$CAS5" "$PIONC" cache pack-ci --json --used-since "$CUT")"
echo "pack-ci --used-since -> $OUT"
jassert "$OUT" 'd["used_since"] == '"$CUT"' and d["working_set"]["removed_entries"] > 0 and d["working_set"]["kept_entries"] > 0 and d["working_set"]["removed_bytes"] > 0 and d["failed_evictions"] == 0' "--used-since report"
PR="$(PION_CACHE_DIR="$CAS5" "$PIONC" cache prune --json)"
jassert "$PR" 'd["evicted"] == 0 and d["before_bytes"] == d["after_bytes"]' "index consistent after --used-since"
PION_CACHE_DIR="$CAS5" "$PIONC" build --release --diag-compile="$TMP_DIR/d5e.json" -o "$TMP_DIR/p5plain" "$P5/app" > /dev/null
set -- $(cas_hm "$TMP_DIR/d5e.json")
[ "$1" = 2 ] && [ "$2" = 0 ] || fail "working set: plain build expected 2 hit / 0 miss, got $*"
prof_build "$TMP_DIR/d5f.json"
set -- $(cas_hm "$TMP_DIR/d5f.json")
[ "$1" = 2 ] && [ "$2" = 0 ] || fail "working set: --profile build expected 2 hit / 0 miss (its .syms were used), got $*"
PION_CACHE_DIR="$CAS5" "$PIONC" build --release --diag-compile="$TMP_DIR/d5g.json" -o "$TMP_DIR/o5bin" "$P5/other" > /dev/null
set -- $(cas_hm "$TMP_DIR/d5g.json")
[ "$1" = 1 ] && [ "$2" = 1 ] || fail "working set: other5's own unit should be gone (1 hit liba / 1 miss), got $*"
RC=0
OUT="$(PION_CACHE_DIR="$CAS5" "$PIONC" cache pack-ci --json --used-since soon)" || RC=$?
[ "$RC" -ne 0 ] || fail "--used-since soon exited 0"
jassert "$OUT" 'd["ok"] is False and "--used-since" in d["error"]' "bad --used-since fails closed"
# `--used-since` failures are kept when `--max-mb N` (N > 0) runs after it.
if [ "$(id -u)" -ne 0 ]; then
  python3 - "$CAS5/index.tsv" <<'PY'
import sys
p = sys.argv[1]
rows = [l.split("\t") for l in open(p).read().splitlines() if l.strip()]
open(p, "w").write("".join("%s\t%s\t1000\n" % (r[0], r[1]) for r in rows))
PY
  chmod a-w "$CAS5/obj"
  RC=0
  OUT="$(PION_CACHE_DIR="$CAS5" "$PIONC" cache pack-ci --json --used-since "$(date +%s)" --max-mb 1000)" || RC=$?
  chmod u+w "$CAS5/obj"
  echo "pack-ci --used-since --max-mb (read-only obj/) -> $OUT"
  jassert "$OUT" 'd["failed_evictions"] > 0 and d["max_mb"] == 1000' "--used-since failures survive --max-mb N"
fi
echo "[PASS] pack-ci --used-since working set"

echo "[SUMMARY] cache_pack_ci_and_key: cache key + pack-ci (default, drop flags, max-mb, live pin, locks, .syms kept, used-since) passed"
