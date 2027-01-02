#!/bin/sh
# End-to-end tests for the CI cache-governance subcommands
# `pionc cache pack-ci` and `pionc cache key` (SPEC.md, "pionc cache"):
#   1. `cache key`: text == JSON `key`; byte-identical under different
#      `ImageVersion`; editing a lockfile changes only `locks_hash`/`key`
#      (never `restore_prefix`); `--locks` order/duplicates do not matter;
#      `--slot`/`--prefix` take effect; bad tokens, a missing lockfile and a
#      missing `--cc` fail closed.
#   2. `cache pack-ci` (default): adopts back every row of a lost index (same
#      keys and sizes), reaps dead `pins/`, `ssa_tmp/`, `ws_stage/`,
#      `inflight/`, `.pion_ld.*` / `.pion_ws.*` / `*.tmp.*` and the bare git
#      mirrors, keeps `ssa/` / `testbin/` / `bin/`, user files and symlink
#      targets; the next native build (`--offline`, no bare repo left) and the
#      next Wasm32 build are 100% CAS hits.
#   3. `--drop-ssa` / `--drop-testbin` / `--drop-bin` remove those buckets and
#      their `index.tsv` rows while `--drop-testbin` keeps `testmeta/` (rows and
#      files; a test object gone with `testbin/` misses and rewrites its entry),
#      `--drop-testmeta` removes it; `--max-mb 0` LRU-evicts every unpinned row
#      while a live peer's pinned key survives every drop.
#   4. `--locks` keeps checkouts referenced by the lockfiles (40-hex SHA-1 and
#      64-hex SHA-256 revs, `pion.toml` + sibling `pion.lock`), closed over
#      the manifests of cached checkouts — monorepo `subdir`s, a diamond that
#      reaches a second package of an already-kept commit, in-repo `path`
#      deps — and prunes the rest; a missing or empty lockfile list fails
#      closed before anything is removed. With no live CAS session the fresh
#      staging a killed run left (a dead pid's unlocked `.pion_ws.*` /
#      `.reaping.*`, foreign names) goes at once, held or live ones stay;
#      after every drop flag + `--used-since` on two generations, a warm
#      `--release` build hits 100% and leaves `obj/` untouched.
#   5. `--drop-ssa` keeps `ssa/*.syms`, so a `--profile` build still hits;
#      a unit missed for a lost sidecar reports `profile_syms_missing`;
#      `--used-since` keeps the rows used since then (a plain and a profiled
#      rebuild hit 100%) and drops the rest.
#   6. A test pool killed at a FIFO-held link keeps its progress (published
#      binaries and per-job `testmeta`), a live run's temporaries and
#      published files survive `pack-ci --max-mb 0` and `prune` and a session
#      that starts mid-reap keeps its temporaries (FIFO-held pack-ci), adoption
#      goes by file ownership and format (empty `.pionsig`, `uctmp_`, re-size),
#      ghost rows leave the index only once all their buckets were listed, and
#      package names containing `.tmp.` / `.s.` / `.ssa.` stay artifacts.
#
# Usage: sh tests/e2e/cache_pack_ci_and_key/run_e2e.sh <pionc>
set -eu
# This suite counts links, test-binary runs, batches and CAS files: run every
# test (the `testres/` cache would serve unchanged pure passes without them).
export PION_NO_TEST_CACHE=1
. "$(dirname -- "$0")/../lib.sh"

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  *) PIONC="$(CDPATH= cd -- "$(dirname -- "$PIONC")" && pwd)/$(basename -- "$PIONC")" ;;
esac

TMP_DIR="$(mktemp -d)"
_IDX_TAB="$(printf '\t')"
_IDX_CR="$(printf '\r')"
age_index_1000() {
  _ai_tmp="$1.tmp"
  while IFS="$_IDX_TAB" read -r _ai_k _ai_sz _ai_rest || [ -n "$_ai_k$_ai_sz" ]; do
    [ -n "$_ai_k" ] || continue
    _ai_sz="${_ai_sz%"$_IDX_CR"}"
    printf '%s\t%s\t1000\n' "$_ai_k" "$_ai_sz"
  done < "$1" > "$_ai_tmp"
  mv -f "$_ai_tmp" "$1"
}
HOLDER_PID=""
cleanup() {
  # Release any wrapper `CC` / pack-ci still waiting on a handshake FIFO.
  for f in "$TMP_DIR"/s6*/go "$TMP_DIR"/s6*/reap.go; do
    [ -p "$f" ] && python3 -S -c 'import os, sys; os.write(os.open(sys.argv[1], os.O_WRONLY | os.O_NONBLOCK), b"stop\n")' "$f" 2>/dev/null || true
  done
  if [ -n "$HOLDER_PID" ]; then
    kill "$HOLDER_PID" 2>/dev/null || true
    wait "$HOLDER_PID" 2>/dev/null || true
  fi
  chmod -R u+w "$TMP_DIR" 2>/dev/null || true
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

# write_fifo <fifo> <line> [holder pid]. A shell redirection can fail with
# EINTR on SIGCHLD on macOS. Python retries interrupted calls. Bound the
# handshake even if the reader exits, and keep the lock holder's early exit check.
export FIFO_WRITER="$TMP_DIR/write_fifo.py"
wf > "$FIFO_WRITER" <<'PY'
import os, signal, sys, time
fifo, line = sys.argv[1:3]
deadline = time.monotonic() + 30

def check_reader(signum, frame):
    if time.monotonic() >= deadline:
        raise TimeoutError("reader timed out")
    if len(sys.argv) > 3:
        os.kill(int(sys.argv[3]), 0)

signal.signal(signal.SIGALRM, check_reader)
signal.setitimer(signal.ITIMER_REAL, 0.1 if len(sys.argv) > 3 else 30, 0.1)
try:
    with os.fdopen(os.open(fifo, os.O_WRONLY), "w") as f:
        signal.setitimer(signal.ITIMER_REAL, 0)
        print(line, file=f)
except OSError as e:
    sys.exit("write %s: %s" % (fifo, e))
PY
write_fifo() { python3 -S "$FIFO_WRITER" "$@"; }

# wait_fifo <fifo> <pid>: wait for a line on <fifo> against one deadline, failing
# at once if <pid> ends first (a writer fd of our own keeps the FIFO from
# reporting EOF meanwhile).
wait_fifo() {
  python3 -S - "$1" "$2" <<'PY'
import os, select, sys, time
fd = os.open(sys.argv[1], os.O_RDONLY | os.O_NONBLOCK)
keep = os.open(sys.argv[1], os.O_WRONLY | os.O_NONBLOCK)
pid, end = int(sys.argv[2]), time.time() + 120
while time.time() < end:
    if select.select([fd], [], [], 0.5)[0] and os.read(fd, 64):
        sys.exit(0)
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        sys.exit("process %d exited before the handshake" % pid)
sys.exit("timeout")
PY
}

fail() {
  echo "FAIL (cache_pack_ci_and_key): $*" >&2
  exit 1
}

jassert() { # jassert <json> <expr over d> <what> [<expr> <what> ...]
  _json=$1
  shift
  printf '%s' "$_json" | python3 -S -c '
import json, sys
d = json.load(sys.stdin)
if len(sys.argv) < 3 or len(sys.argv) % 2 != 1:
    sys.exit("expected expression/description pairs")
for i in range(1, len(sys.argv), 2):
    if not eval(sys.argv[i]):
        sys.exit("assertion failed: %s: %s\n%s" % (sys.argv[i+1], sys.argv[i], json.dumps(d)))
' "$@"
}

age_all() { # age_all <dir>: every file one hour old (a restored CI cache)
  python3 -S - "$1" <<'PY'
import os, sys, time
t = time.time() - 3600
for d, _, fs in os.walk(sys.argv[1]):
    for f in fs:
        p = os.path.join(d, f)
        if not os.path.islink(p):
            os.utime(p, (t, t))
PY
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

keys_and_locks() {
trap cleanup EXIT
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
jassert "$KJ1" 'd["ok"] is True and d["key"] == "'"$K_TXT"'"' "text key == JSON key" \
  'd["os_arch"] in ("linux-x64","linux-arm64","linux-riscv64","darwin-arm64","darwin-x64","win32-x64","win32-arm64")' "os_arch enum" \
  'all(len(d[k]) == 16 and all(c in "0123456789abcdef" for c in d[k]) for k in ("pion_id","cc_abi","locks_hash"))' "16-hex ids" \
  'd["key"] == "pion-cas-v1-default-%s-%s-%s-%s" % (d["os_arch"], d["pion_id"], d["cc_abi"], d["locks_hash"])' "key layout" \
  'd["restore_prefix"] == d["key"][:-len(d["locks_hash"])] and d["restore_prefix"].endswith("-")' "restore_prefix layout"
KN="$("$PIONC" cache key --json)"
jassert "$KN" 'd["locks_hash"] == "none" and d["key"].endswith("-none")' "no --locks -> none"
# Order and duplicates of --locks do not matter; content does.
KAB="$("$PIONC" cache key --json --locks a.lock,b.lock)"
KBA="$("$PIONC" cache key --json --locks=b.lock,./a.lock,b.lock)"
[ "$KAB" = "$KBA" ] || fail "--locks order/duplicates changed the key: $KAB vs $KBA"
printf 'lock-a v2\n' > "$W/a.lock"
KJ3="$("$PIONC" cache key --json --locks a.lock)"
python3 -S - "$KJ1" "$KJ3" "$K_TXT" <<'PY'
import json, sys
old, new = map(json.loads, sys.argv[1:3])
if new["restore_prefix"] != old["restore_prefix"]:
    sys.exit("lock edit changed restore_prefix")
if new["locks_hash"] == old["locks_hash"] or new["key"] == sys.argv[3]:
    sys.exit("lock edit did not change locks_hash/key")
if new["pion_id"] != old["pion_id"] or new["cc_abi"] != old["cc_abi"]:
    sys.exit("lock edit changed pion_id/cc_abi")
PY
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

# Crash leftovers / transient state (real `drv_tmp_tag` shapes).
LEG="1796000000000_0123456789ab"
mkdir -p "$CAS/pins" "$CAS/ssa_tmp/.pion_ws.99999.7" "$CAS/ws_stage/.pion_ws.99999.8" "$CAS/.pion_ld.99999.3" "$CAS/obj/.pion_ld.99999.4" "$CAS/inflight"
printf 'dead\n' > "$CAS/pins/99999_1_1.pin"
: > "$CAS/pins/99999_1_1.pin.lock"
: > "$CAS/ssa_tmp/.pion_ws.99999.7/.lock"
printf 'x' > "$CAS/ssa_tmp/.pion_ws.99999.7/a.ssa"
: > "$CAS/ws_stage/.pion_ws.99999.8/.lock"
printf 'x' > "$CAS/ws_stage/.pion_ws.99999.8/src.pion"
printf 'x' > "$CAS/.pion_ld.99999.3/app"
printf 'x' > "$CAS/obj/.pion_ld.99999.4/a.o"
printf 'x' > "$CAS/obj/abc.o.tmp.${LEG}"
printf 'x' > "$CAS/index.tsv.tmp.${LEG}"
mkdir -p "$CAS/ssa/.pion_ld.99999.5"
printf 'x' > "$CAS/ssa/.pion_ld.99999.5/w.ssa"
printf 'x' > "$CAS/ssa/abc.ssa.tmp.${LEG}"
# Temporary names of compilers before every one went through `drv_tmp_path`.
mkdir -p "$CAS/testbin/.pion_uc.${LEG}"
printf 'x' > "$CAS/testbin/.pion_uc.${LEG}/b"
printf 'x' > "$CAS/obj/abc.o.s.${LEG}_3"
printf 'x' > "$CAS/testbin/abc.ssa.${LEG}"
# A profiled Wasm32 link's temporary symbol sidecar (`<tmp>.syms`).
printf 'x' > "$CAS/bin/wasm_${H2:=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef}.wasm.tmp.${LEG}.syms"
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

# The index is lost too (a run killed before it wrote it, or a cache restored
# without it) and every file is an hour old: pack-ci adopts every artifact back
# under the very key and size its writer recorded.
IDX_BEFORE="$(cut -f1,2 "$CAS/index.tsv" | sort)"
rm -f "$CAS/index.tsv"
age_all "$CAS"
OUT="$("$PIONC" cache pack-ci --json)"
echo "pack-ci (default) -> $OUT"
[ "$(cut -f1,2 "$CAS/index.tsv" | sort)" = "$IDX_BEFORE" ] || fail "adopted index differs from the written one: $(cut -f1,2 "$CAS/index.tsv" | sort | diff - "$(printf '%s\n' "$IDX_BEFORE" > "$TMP_DIR/idx_before"; echo "$TMP_DIR/idx_before")")"
jassert "$OUT" 'd["adopted_index_rows"] == '"$(printf '%s\n' "$IDX_BEFORE" | grep -c .)" "every row adopted back" \
  'd["ok"] is True and d["action"] == "pack-ci"' "pack-ci ok" \
  'd["cache_dir"] == "'"$CAS"'" and d["git_dir"].endswith("/cas/git")' "pack-ci dirs" \
  'd["after_bytes"] < d["before_bytes"] and d["removed_files"] > 0' "pack-ci shrinks" \
  'all(x in d["removed_dirs"] for x in ("pins","ssa_tmp","ws_stage","inflight","git/repos-v2","git/trash"))' "removed_dirs" \
  'not any(x in d["removed_dirs"] for x in ("ssa","testbin","testmeta","bin"))' "reusable buckets kept" \
  'd["evicted_entries"] == 0 and d["max_mb"] is None and d["kept_git_revs"] == 1 and d["pruned_git_revs"] == 0' "pack-ci counters"
for p in pins ssa_tmp ws_stage inflight .pion_ld.99999.3 obj/.pion_ld.99999.4 obj/abc.o.tmp.${LEG} index.tsv.tmp.${LEG} ssa/.pion_ld.99999.5 ssa/abc.ssa.tmp.${LEG} "testbin/.pion_uc.${LEG}" "obj/abc.o.s.${LEG}_3" "testbin/abc.ssa.${LEG}" "bin/wasm_${H2}.wasm.tmp.${LEG}.syms"; do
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
  while IFS= read -r _idx_line || [ -n "$_idx_line" ]; do
    _idx_line="${_idx_line%"$_IDX_CR"}"
    case "$_idx_line" in
      *[!" $_IDX_TAB"]*) printf '%s\n' "${_idx_line%%"$_IDX_TAB"*}" ;;
    esac
  done < "$CAS/index.tsv"
}
idx_keys | grep -q '^testbin:' || fail "no testbin rows before --drop-testbin"
idx_keys | grep -q '^testmeta:' || fail "no testmeta rows before --drop-testbin"
TM_BEFORE="$(ls "$CAS/testmeta" | sort)"
OUT="$("$PIONC" cache pack-ci --json --drop-ssa --drop-testbin --drop-bin)"
echo "pack-ci --drop-* -> $OUT"
jassert "$OUT" 'all(x in d["removed_dirs"] for x in ("ssa","testbin","bin")) and "testmeta" not in d["removed_dirs"] and d["dropped_index_rows"] > 0' "drop flags"
for b in ssa bin; do
  [ ! -e "$CAS/$b" ] || fail "--drop-* left $b/"
done
# `--drop-testbin` drops linked test executables but keeps reusable `testbin/*.o` (and `*.reach`).
[ -d "$CAS/testbin" ] || fail "--drop-testbin removed reusable testbin/*.o"
if ls "$CAS/testbin" | grep -qvE '\.(o|reach)$'; then
  fail "--drop-testbin left non-.o/.reach entries in testbin/: $(ls "$CAS/testbin")"
fi
[ "$(ls "$CAS/testmeta" | sort)" = "$TM_BEFORE" ] || fail "--drop-testbin removed testmeta/ entries"
if idx_keys | grep -q '^nativebin:\|^wasmbin:'; then fail "index still lists dropped bin buckets"; fi
if idx_keys | grep '^testbin:' | grep -qvE '\.(o|reach)$'; then
  fail "index still lists dropped testbin executables: $(idx_keys | grep '^testbin:')"
fi
[ "$(idx_keys | grep '^testmeta:' | sed 's/^testmeta://' | sort)" = "$TM_BEFORE" ] || fail "testmeta rows do not match testmeta/ after --drop-testbin"
PR="$("$PIONC" cache prune --json)"
jassert "$PR" 'd["evicted"] == 0 and d["before_bytes"] == d["after_bytes"]' "index consistent after --drop-*"
# The kept `testmeta/` + `testbin/*.o` let the next run hit without re-emitting
# or calling QBE, only relinking the dropped test executable.
TR="$(PION_CAS_TRACE=1 "$PIONC" test --json --offline "$W/app" 2>&1)" || { printf '%s\n' "$TR" >&2; fail "test after --drop-testbin"; }
printf '%s\n' "$TR" | grep -q '"failed":0' || { printf '%s\n' "$TR" >&2; fail "test after --drop-testbin"; }
printf '%s\n' "$TR" | grep -q '^\[cas\] testmeta=.* HIT okey=' || { printf '%s\n' "$TR" >&2; fail "expected testmeta HIT with kept testbin/*.o"; }
printf '%s\n' "$TR" | grep -q 'obj=HIT' || { printf '%s\n' "$TR" >&2; fail "expected obj=HIT relink with kept testbin/*.o"; }
idx_keys | grep -q '^testbin:' || fail "test after --drop-testbin wrote no testbin rows"
OUT="$("$PIONC" cache pack-ci --json --drop-testmeta)"
echo "pack-ci --drop-testmeta -> $OUT"
jassert "$OUT" '"testmeta" in d["removed_dirs"] and "testbin" not in d["removed_dirs"] and d["dropped_index_rows"] > 0' "--drop-testmeta"
[ ! -e "$CAS/testmeta" ] || fail "--drop-testmeta left testmeta/"
idx_keys | grep -q '^testmeta:' && fail "index still lists testmeta rows after --drop-testmeta"
idx_keys | grep -q '^testbin:' || fail "--drop-testmeta removed testbin rows"
PR="$("$PIONC" cache prune --json)"
jassert "$PR" 'd["evicted"] == 0 and d["before_bytes"] == d["after_bytes"]' "index consistent after --drop-testmeta"

# --drop-cstub strips indexed and unindexed `obj/cstub_<64hex>.{o,pionscan}` and
# `obj/cstub_dep_<64hex>.deps` while keeping ordinary `.o`, `obj/rc_*.res`,
# non-CAS `obj/cstub_custom.o`, `sig/` and `ssa/` intact.
CH1="$(printf 'a%.0s' $(seq 1 64))"
CH2="$(printf 'b%.0s' $(seq 1 64))"
CH3="$(printf 'c%.0s' $(seq 1 64))"
OH1="$(printf 'd%.0s' $(seq 1 64))"
RH1="$(printf 'e%.0s' $(seq 1 64))"
mkdir -p "$CAS/obj" "$CAS/sig" "$CAS/ssa"
printf 'cstub1' > "$CAS/obj/cstub_${CH1}.o"
printf 'pscan-v2:0\n' > "$CAS/obj/cstub_${CH1}.pionscan"
printf 'deps' > "$CAS/obj/cstub_dep_${CH2}.deps"
printf 'cstub3' > "$CAS/obj/cstub_${CH3}.o"
printf 'custom' > "$CAS/obj/cstub_custom.o"
printf 'ordobj' > "$CAS/obj/${OH1}.o"
printf 'winres' > "$CAS/obj/rc_${RH1}.res"
printf 'sigtxt' > "$CAS/sig/${OH1}.pionsig"
printf 'ssatxt' > "$CAS/ssa/${OH1}.ssa"
NOWMS_CS="$(date +%s)000"
printf 'cstub_%s\t17\t%s\ncstub_dep_%s\t4\t%s\n%s\t18\t%s\nrc_%s\t6\t%s\n' \
  "$CH1" "$NOWMS_CS" "$CH2" "$NOWMS_CS" "$OH1" "$NOWMS_CS" "$RH1" "$NOWMS_CS" >> "$CAS/index.tsv"
OUT="$("$PIONC" cache pack-ci --json)"
jassert "$OUT" '"obj/cstub" not in d["removed_dirs"] and "obj" not in d["removed_dirs"]' "default pack-ci keeps cstub"
[ -f "$CAS/obj/cstub_${CH1}.o" ] && [ -f "$CAS/obj/cstub_${CH1}.pionscan" ] && [ -f "$CAS/obj/cstub_dep_${CH2}.deps" ] && [ -f "$CAS/obj/cstub_${CH3}.o" ] || fail "default pack-ci removed cstub files"
OUT="$("$PIONC" cache pack-ci --json --drop-cstub)"
echo "pack-ci --drop-cstub -> $OUT"
jassert "$OUT" '"obj/cstub" in d["removed_dirs"] and "obj" not in d["removed_dirs"] and d["dropped_index_rows"] >= 2' "--drop-cstub report"
for p in "obj/cstub_${CH1}.o" "obj/cstub_${CH1}.pionscan" "obj/cstub_dep_${CH2}.deps" "obj/cstub_${CH3}.o"; do
  [ ! -e "$CAS/$p" ] || fail "--drop-cstub left $p"
done
for p in "obj/${OH1}.o" "obj/rc_${RH1}.res" "obj/cstub_custom.o" "sig/${OH1}.pionsig" "ssa/${OH1}.ssa"; do
  [ -f "$CAS/$p" ] || fail "--drop-cstub removed $p"
done
idx_keys | grep -qE '^cstub_(dep_)?[0-9a-f]{64}$' && fail "index still lists cstub rows after --drop-cstub"
idx_keys | grep -qx "cstub_custom" || fail "--drop-cstub dropped non-CAS cstub_custom row"
idx_keys | grep -qx "$OH1" || fail "--drop-cstub dropped ordinary object row"
idx_keys | grep -qx "rc_${RH1}" || fail "--drop-cstub dropped rc resource row"
PR="$("$PIONC" cache prune --json)"
jassert "$PR" 'd["evicted"] == 0 and d["before_bytes"] == d["after_bytes"]' "index consistent after --drop-cstub"
OUT2="$("$PIONC" cache pack-ci --json --drop-cstub)"
jassert "$OUT2" 'd["ok"] is True and d["removed_files"] == 0 and d["removed_dirs"] == []' "--drop-cstub idempotent"
rm -f "$CAS/obj/cstub_custom.o"
"$PIONC" test --json --offline "$W/app" | grep -q '"failed":0' || fail "test after --drop-testmeta"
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
python3 -S - "$CAS/pins/424242_1_1.pin.lock" "$TMP_DIR/ready" "$TMP_DIR/release" <<'PY' &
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
NOWMS="$(date +%s)000"
printf 'fsum:%s\t1\t%s\nusig:%s\t0\t%s\n' "$H1" "$NOWMS" "$H0" "$NOWMS" >> "$CAS/index.tsv"
OUT="$("$PIONC" cache pack-ci --json --drop-bin --max-mb 0)"
echo "pack-ci --drop-bin --max-mb 0 (live pin) -> $OUT"
jassert "$OUT" 'd["max_mb"] == 0 and d["evicted_entries"] > 0 and d["removed_files"] >= d["evicted_entries"]' "--max-mb 0 evicts (counted in removed_files)" \
  '"bin" in d["removed_dirs"]' "--drop-bin with a pinned survivor still reports bin"
[ -f "$CAS/bin/$BIN_FILE" ] || fail "pinned binary removed by pack-ci"
[ ! -e "$CAS/usig/$H1.fsum" ] && [ ! -e "$CAS/usig/$H0.sig" ] || fail "--max-mb 0 kept a tiny unpinned row's file"
REMAIN="$(idx_keys)"
[ "$REMAIN" = "$BIN_KEY" ] || fail "index after --max-mb 0 should hold only the pinned key, got: $REMAIN"
[ -f "$CAS/pins/424242_1_1.pin.lock" ] || fail "live pin lock removed"
write_fifo "$TMP_DIR/release" release "$HOLDER_PID"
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
jassert "$OUT" 'd["ok"] is True and d["kept_git_revs"] == 3 and d["pruned_git_revs"] == 2' "--locks counters" \
  '"git/checkouts" in d["removed_dirs"] and "git/sparse" in d["removed_dirs"]' "--locks removed_dirs"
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
hex40() {
  if command -v sha1sum >/dev/null 2>&1; then
    _h="$(printf '%s' "$1" | sha1sum)"
    printf '%s\n' "${_h%% *}"
  elif command -v shasum >/dev/null 2>&1; then
    _h="$(printf '%s' "$1" | shasum -a 1)"
    printf '%s\n' "${_h%% *}"
  else
    printf '%s' "$1" | python3 -S -c 'import hashlib,sys; print(hashlib.sha1(sys.stdin.buffer.read()).hexdigest())'
  fi
}
hex64() {
  if command -v sha256sum >/dev/null 2>&1; then
    _h="$(printf '%s' "$1" | sha256sum)"
    printf '%s\n' "${_h%% *}"
  elif command -v shasum >/dev/null 2>&1; then
    _h="$(printf '%s' "$1" | shasum -a 256)"
    printf '%s\n' "${_h%% *}"
  else
    printf '%s' "$1" | python3 -S -c 'import hashlib,sys; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())'
  fi
}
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

# A run killed by a CI timeout leaves fresh staging entries behind: a dead
# pid's `.pion_ws.*` without its `.lock` (killed between `mkdir` and taking
# it), a half-deleted `.reaping.*`, a foreign name. With no live CAS session,
# pack-ci clears them whatever their age; a held `.lock` or a live pid's
# entry stays, and with a live session nothing fresh goes.
CAS9="$TMP_DIR/cas9"
DEAD_PID="$(sh -c 'echo $$')"
FRESH9="ws_stage/.pion_ws.$DEAD_PID.1 ssa_tmp/.pion_ws.$DEAD_PID.2 ssa_tmp/.reaping.$DEAD_PID.3 priv_obj/.pion_ws.$DEAD_PID.4 ws_stage/unknown"
for d in $FRESH9; do
  mkdir -p "$CAS9/$d"
  printf 'x' > "$CAS9/$d/f"
done
# A stray top-level file, and a dead pid's stage name that is a symlink to a
# directory outside holding an unheld `.lock`: never followed, never counted.
printf 'abc' > "$CAS9/ws_stage/stray.txt"
mkdir -p "$TMP_DIR/outside9"
: > "$TMP_DIR/outside9/.lock"
printf 'outside' > "$TMP_DIR/outside9/data"
# The target is an hour old, the links are fresh: an age read through a link
# would make them look stale.
python3 -S -c 'import os, sys, time
t = time.time() - 3600
for p in sys.argv[1:]:
    os.utime(p, (t, t))' "$TMP_DIR/outside9/.lock" "$TMP_DIR/outside9/data" "$TMP_DIR/outside9"
ln -s "$TMP_DIR/outside9" "$CAS9/ws_stage/.pion_ws.$DEAD_PID.9"
ln -s "$TMP_DIR/outside9" "$CAS9/ws_stage/.reaping.$DEAD_PID.10"
mkdir -p "$CAS9/ws_stage/.pion_ws.$$.5" "$CAS9/ssa_tmp/.pion_ws.$DEAD_PID.6" "$CAS9/pins"
printf 'x' > "$CAS9/ws_stage/.pion_ws.$$.5/f"
printf 'x' > "$CAS9/ssa_tmp/.pion_ws.$DEAD_PID.6/f"
printf 'k\n' > "$CAS9/pins/434343_1_1.pin"
mkfifo "$TMP_DIR/r9" "$TMP_DIR/p9" "$TMP_DIR/q9"
python3 -S - "$CAS9/ssa_tmp/.pion_ws.$DEAD_PID.6/.lock" "$CAS9/pins/434343_1_1.pin.lock" "$TMP_DIR/r9" "$TMP_DIR/p9" "$TMP_DIR/q9" <<'PY' &
import fcntl, sys
st = open(sys.argv[1], "a+")
fcntl.flock(st, fcntl.LOCK_EX)
pin = open(sys.argv[2], "a+")
fcntl.flock(pin, fcntl.LOCK_EX)
open(sys.argv[3], "w").write("ready\n")
open(sys.argv[4]).read()
fcntl.flock(pin, fcntl.LOCK_UN)
pin.close()
open(sys.argv[3], "w").write("unpinned\n")
open(sys.argv[5]).read()
PY
HOLDER_PID=$!
holder_says() { # holder_says <what>: the holder's next line on r9, failing if it exits first or within 30 s
  python3 -S - "$TMP_DIR/r9" "$HOLDER_PID" "$1" <<'PY' || fail "lock holder: no '$1' (exited or timed out)"
import os, select, sys, time
fifo, pid, want = sys.argv[1], int(sys.argv[2]), sys.argv[3]
fd = os.open(fifo, os.O_RDWR | os.O_NONBLOCK)  # also a writer: no EOF spin before the holder opens it
buf, deadline = b"", time.time() + 30
while time.time() < deadline:
    r, _, _ = select.select([fd], [], [], 0.2)
    if r:
        chunk = os.read(fd, 64)
        buf += chunk
        if buf.strip() == want.encode():
            sys.exit(0)
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        sys.exit(1)
sys.exit(1)
PY
}
holder_says ready
OUT="$("$PIONC" cache pack-ci --json --cache-dir "$CAS9" --git-dir "$TMP_DIR/nogit9")"
echo "pack-ci (live session, fresh staging) -> $OUT"
for d in $FRESH9; do
  [ -f "$CAS9/$d/f" ] || fail "pack-ci removed fresh $d while a CAS session was live"
done
[ -f "$CAS9/ws_stage/stray.txt" ] && [ -L "$CAS9/ws_stage/.pion_ws.$DEAD_PID.9" ] && [ -L "$CAS9/ws_stage/.reaping.$DEAD_PID.10" ] || fail "pack-ci removed fresh entries while a CAS session was live"
jassert "$OUT" 'd["removed_files"] == 0 and d["removed_bytes"] == 0' "nothing fresh removed with a live session"
write_fifo "$TMP_DIR/p9" go "$HOLDER_PID" || fail "lock holder: did not take p9 (exited or timed out)"
holder_says unpinned
OUT="$("$PIONC" cache pack-ci --json --cache-dir "$CAS9" --git-dir "$TMP_DIR/nogit9")"
echo "pack-ci (quiescent, fresh staging) -> $OUT"
for d in $FRESH9 priv_obj ws_stage/stray.txt "ws_stage/.pion_ws.$DEAD_PID.9" "ws_stage/.reaping.$DEAD_PID.10"; do
  [ ! -e "$CAS9/$d" ] && [ ! -L "$CAS9/$d" ] || fail "quiescent pack-ci left fresh $d of a killed run"
done
[ -f "$TMP_DIR/outside9/.lock" ] && [ "$(cat "$TMP_DIR/outside9/data")" = outside ] || fail "pack-ci touched the target of a symlinked stage"
[ -f "$CAS9/ws_stage/.pion_ws.$$.5/f" ] || fail "quiescent pack-ci removed a live pid's fresh unlocked stage"
[ -f "$CAS9/ssa_tmp/.pion_ws.$DEAD_PID.6/f" ] || fail "quiescent pack-ci removed a stage whose .lock is held"
# 5 one-byte files + the 3-byte stray file; the symlink counts nothing.
jassert "$OUT" 'd["removed_files"] == 6 and d["removed_bytes"] == 8' "quiescent fresh staging counted exactly" \
  '"priv_obj" in d["removed_dirs"] and "ws_stage" in d["removed_dirs"]' "quiescent fresh staging dirs"
write_fifo "$TMP_DIR/q9" go "$HOLDER_PID" || fail "lock holder: did not take q9 (exited or timed out)"
wait "$HOLDER_PID" || fail "lock holder failed"
HOLDER_PID=""
rm -rf "$CAS9/ws_stage/.pion_ws.$$.5"
OUT="$("$PIONC" cache pack-ci --json --cache-dir "$CAS9" --git-dir "$TMP_DIR/nogit9")"
[ ! -e "$CAS9/ssa_tmp" ] && [ ! -e "$CAS9/ws_stage" ] || fail "staging roots left once their holders exited: $(find "$CAS9" | head -20)"
echo "[PASS] pack-ci quiescent fresh staging of a killed run"

# Two generations of a workspace (c_sources dep, tests, a binary) packed with
# every drop flag and --used-since: the next warm --release build hits every
# unit and leaves obj/ as it was (no object nor `.osha` sidecar rewritten:
# fingerprints are exact, PION_TEST_STAT_RACY_MS=0, so a stale one would be
# re-hashed and written); the index only gains the relinked binary's row.
W8="$TMP_DIR/w8"
CAS8="$TMP_DIR/cas8"
mkdir -p "$W8/dep/src" "$W8/dep/csrc" "$W8/lib/src" "$W8/app/src" "$CAS8"
printf '[package]\nname = "dep8"\nversion = "0.1.0"\n\n[link]\nc_sources = ["csrc/dep8.c"]\n' > "$W8/dep/pion.toml"
printf '#include <stdint.h>\nint64_t dep8_c(void) { return 40; }\n' > "$W8/dep/csrc/dep8.c"
printf 'extern "C" fn dep8_c() -> Int64\npub fn dep8_num() -> Int64 { unsafe { dep8_c() } }\n' > "$W8/dep/src/lib.pion"
printf '[package]\nname = "lib8"\nversion = "0.1.0"\n\n[dependencies]\ndep8 = { path = "../dep" }\n' > "$W8/lib/pion.toml"
printf 'import "dep8"\npub fn lib8_num() -> Int64 { dep8::dep8_num() + 1L }\n' > "$W8/lib/src/lib.pion"
printf 'test "lib8_ok" { debug_assert(lib8_num() == 41L, "lib8") }\n' > "$W8/lib/src/lib_test.pion"
printf '[package]\nname = "app8"\nversion = "0.1.0"\n\n[dependencies]\nlib8 = { path = "../lib" }\n' > "$W8/app/pion.toml"
printf 'import "lib8"\npub fn main(world : World) -> Int {\n  io_println(world, lib8::lib8_num().to_string())\n  0\n}\n' > "$W8/app/src/main.pion"
printf 'test "app8_ok" { debug_assert(lib8::lib8_num() == 41L, "app8") }\n' > "$W8/app/src/app_test.pion"
gen8() {
  PION_TEST_STAT_RACY_MS=0 PION_CACHE_DIR="$CAS8" "$PIONC" build --release -o "$TMP_DIR/app8" "$W8/app" > /dev/null || fail "app8 build"
  for p8 in app lib; do
    T8="$(PION_TEST_STAT_RACY_MS=0 PION_CACHE_DIR="$CAS8" "$PIONC" test --json "$W8/$p8")" || fail "$p8 tests exited non-zero: $T8"
    printf '%s' "$T8" | grep -q '"failed":0' || fail "$p8 tests: $T8"
  done
}
gen8
printf 'import "dep8"\npub fn lib8_num() -> Int64 { dep8::dep8_num() + 2L - 1L }\n' > "$W8/lib/src/lib.pion"
gen8
age_index_1000 "$CAS8/index.tsv"
CUT8="$(date +%s)"
gen8
OUT="$(PION_CACHE_DIR="$CAS8" "$PIONC" cache pack-ci --json --drop-ssa --drop-testbin --drop-bin --used-since "$CUT8")"
echo "pack-ci (all drop flags + --used-since, two generations) -> $OUT"
jassert "$OUT" 'd["working_set"]["removed_entries"] > 0 and d["failed_evictions"] == 0' "two-generation working set"
# `--drop-testbin` keeps `testmeta/`, and `--used-since` still governs it: only
# the entries this generation used stay, each with its row (no orphan file).
python3 -S - "$CAS8" "$CUT8" <<'PY' || fail "testmeta/ after --drop-testbin --used-since"
import os, sys
cas, cut_ms = sys.argv[1], int(sys.argv[2]) * 1000
rows = {}
for line in open(os.path.join(cas, "index.tsv")).read().splitlines():
    if line.strip():
        k, _, ms = line.split("\t")[:3]
        rows[k] = int(ms)
tb_dir = os.path.join(cas, "testbin")
assert os.path.isdir(tb_dir), "testbin/*.o dropped"
tb_files = sorted(os.listdir(tb_dir))
assert tb_files and all(f.endswith((".o", ".reach")) for f in tb_files), tb_files
tb_rows = sorted(k[len("testbin:"):] for k in rows if k.startswith("testbin:"))
assert tb_files == tb_rows, (tb_files, tb_rows)
files = sorted(os.listdir(os.path.join(cas, "testmeta")))
tm_rows = sorted(k[len("testmeta:"):] for k in rows if k.startswith("testmeta:"))
assert files and files == tm_rows, (files, tm_rows)
old = [k for k, ms in rows.items() if ms < cut_ms]
assert not old, "rows older than --used-since kept: %s" % old
PY
obj_state() { # obj_state <cas>: name, inode, mtime, ctime, size and SHA-256 of every obj/ file
  python3 -S - "$1" <<'PY'
import hashlib, os, sys
b = os.path.join(sys.argv[1], "obj")
for n in sorted(os.listdir(b)):
    st = os.lstat(os.path.join(b, n))
    h = hashlib.sha256(open(os.path.join(b, n), "rb").read()).hexdigest()
    print(n, st.st_ino, st.st_mtime_ns, st.st_ctime_ns, st.st_size, h)
PY
}
[ "$(ls "$CAS8/obj" | grep -c '\.osha$')" -ge 3 ] || fail "no .osha sidecars to keep: $(ls "$CAS8/obj")"
obj_state "$CAS8" > "$TMP_DIR/obj8.before"
cut -f1 "$CAS8/index.tsv" | sort > "$TMP_DIR/idx8.before"
PION_TEST_STAT_RACY_MS=0 PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS8" "$PIONC" build --release --diag-compile="$TMP_DIR/d8.json" -o "$TMP_DIR/app8" "$W8/app" > /dev/null 2> "$TMP_DIR/t8.err"
python3 -S -c 'import json, sys; c = json.load(open(sys.argv[1]))["cas"]; sys.exit(0 if c["hit"] == 3 and c["miss"] == 0 else "warm after pack-ci: %s" % c)' "$TMP_DIR/d8.json" || fail "warm build after pack-ci missed: $(cat "$TMP_DIR/t8.err")"
grep -q 'cstub=.*dep8.c HIT' "$TMP_DIR/t8.err" || fail "c_source missed after pack-ci: $(cat "$TMP_DIR/t8.err")"
[ "$("$TMP_DIR/app8")" = "41" ] || fail "relinked app8 output"
obj_state "$CAS8" > "$TMP_DIR/obj8.after"
cmp -s "$TMP_DIR/obj8.before" "$TMP_DIR/obj8.after" || fail "warm build rewrote obj/: $(diff "$TMP_DIR/obj8.before" "$TMP_DIR/obj8.after")"
cut -f1 "$CAS8/index.tsv" | sort | comm -13 "$TMP_DIR/idx8.before" - > "$TMP_DIR/idx8.added"
[ "$(grep -c . "$TMP_DIR/idx8.added")" = 1 ] && grep -q '^nativebin:app8_' "$TMP_DIR/idx8.added" || fail "index rows added besides the relinked binary: $(cat "$TMP_DIR/idx8.added")"
cut -f1 "$CAS8/index.tsv" | sort | comm -23 "$TMP_DIR/idx8.before" - | grep -q . && fail "warm build dropped index rows"
echo "[PASS] pack-ci all drop flags + --used-since: warm build 100% hit, obj/ untouched"
}

# Sections 5-7 build independent profile and test caches. Install the
# cleanup trap in each subshell so FIFO releases target its own fixtures.
profile_and_reap() {
trap cleanup EXIT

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
  python3 -S -c 'import json, sys; c = json.load(open(sys.argv[1]))["cas"]; print(c["hit"], c["miss"], c["miss_reasons"].get("profile_syms_missing", 0))' "$1"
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
python3 -S -c '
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
age_index_1000 "$CAS5/index.tsv"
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
  age_index_1000 "$CAS5/index.tsv"
  chmod a-w "$CAS5/obj"
  RC=0
  OUT="$(PION_CACHE_DIR="$CAS5" "$PIONC" cache pack-ci --json --used-since "$(date +%s)" --max-mb 1000)" || RC=$?
  chmod u+w "$CAS5/obj"
  echo "pack-ci --used-since --max-mb (read-only obj/) -> $OUT"
  jassert "$OUT" 'd["failed_evictions"] > 0 and d["max_mb"] == 1000' "--used-since failures survive --max-mb N"
fi
echo "[PASS] pack-ci --used-since working set"

# ============================================================================
# 6. A run killed mid-pool keeps its progress, deterministically: a wrapper `CC`
#    stops `pionc test --jobs 1` at the third test-binary link (FIFO
#    handshake, no `sleep`), when jobs 1 and 2 have published their object,
#    binary and `testmeta` and job 3 holds real temporaries (its staged
#    `testmeta` and test SSA). While that run is live, `pack-ci --max-mb 0`
#    and `prune` (every file aged an hour, as a restored CI cache) keep its
#    temporaries and published `testmeta`; after `kill -9` (checked: the run
#    died of SIGKILL) job 3 left no finished file, the next `pack-ci` reclaims
#    the temporaries, and the rerun hits the two finished jobs.
#    Then files no index row owns: an empty `.pionsig` is adopted (never
#    swept), a one-run `uctmp_` link is swept (never adopted), a row adopted
#    from part of its files is re-sized when the rest appears, and a file a
#    row already owns under another key is not adopted again.
# ============================================================================
CAS6="$TMP_DIR/cas6"
W6="$TMP_DIR/w6"
S6="$TMP_DIR/s6"
mkdir -p "$CAS6" "$S6"
for i in 1 2 3; do
  mkdir -p "$W6/t$i/src"
  printf '[package]\nname = "t%s"\nversion = "0.1.0"\n' "$i" > "$W6/t$i/pion.toml"
  printf 'pub fn f() -> Int {\n  %s\n}\n' "$i" > "$W6/t$i/src/lib.pion"
  printf 'test "t%s" {\n  debug_assert(f() == %s, "f")\n}\n' "$i" "$i" > "$W6/t$i/src/lib_test.pion"
done
printf '[workspace]\nmembers = ["t1", "t2", "t3"]\n' > "$W6/pion.toml"
mkfifo "$S6/ready" "$S6/go" "$S6/reap.ready" "$S6/reap.go"
wf > "$S6/cc" <<'CCEOF'
#!/bin/sh
# The third link step (an `-o`, no -c/-S/-E) reports on $T6/ready and waits on
# $T6/go: `go` links, anything else fails; every other call runs the real compiler.
link=1; out=""; prev=""
for a in "$@"; do
  case "$a" in -c|-S|-E) link=0 ;; esac
  if [ "$prev" = "-o" ]; then out="$a"; fi
  prev="$a"
done
if [ "$link" = 1 ] && [ -n "$out" ]; then
  n=$(( $(cat "$T6/links" 2>/dev/null || echo 0) + 1 ))
  echo "$n" > "$T6/links"
  if [ "$n" = 3 ]; then
    python3 -S "$FIFO_WRITER" "$T6/ready" ready || exit 1
    read -r go < "$T6/go"
    [ "$go" = go ] || exit 3
  fi
fi
exec "$T6_CC" "$@"
CCEOF
chmod +x "$S6/cc"
# The run starts while a `pack-ci` is reaping: pack-ci pauses after its first
# directory (test hook) and goes on once the run is held at its link with its
# temporaries written; it re-checks under the index lock per directory, sees
# the live session and removes none of them.
printf 'x' > "$CAS6/leftover.tmp.1796000000000_0123456789ab"
PION_TEST_REAP_PAUSE="$S6/reap" PION_CACHE_DIR="$CAS6" "$PIONC" cache pack-ci --json > "$TMP_DIR/r6.out" 2>&1 &
RPID=$!
wait_fifo "$S6/reap.ready" "$RPID" || { cat "$TMP_DIR/r6.out" >&2; fail "reap race: pack-ci did not pause"; }
[ ! -e "$CAS6/leftover.tmp.1796000000000_0123456789ab" ] || fail "reap race: pack-ci paused before reaping the root"
PION_NO_ELF_LINK=1 T6="$S6" T6_CC="${CC:-cc}" CC="$S6/cc" PION_CACHE_DIR="$CAS6" "$PIONC" test --jobs 1 --json "$W6" > "$TMP_DIR/t6.out" 2>&1 &
TPID=$!
wait_fifo "$S6/ready" "$TPID" || {
  kill -9 "$TPID" 2>/dev/null || true
  wait "$TPID" 2>/dev/null || true
  write_fifo "$S6/reap.go" go || true
  cat "$TMP_DIR/t6.out" >&2
  fail "killed run: no pause at the third link"
}
TMPS6="$(cd "$CAS6" && ls testmeta/*.tsv.tmp.* testbin/*.ssa.tmp.* 2>/dev/null || true)"
write_fifo "$S6/reap.go" go
wait "$RPID" || fail "reap race: pack-ci failed: $(cat "$TMP_DIR/r6.out")"
for f in $TMPS6; do
  [ -e "$CAS6/$f" ] || fail "reap race: pack-ci removed $f of a session that started while it ran"
done
bins6() { ls "$CAS6/testbin" | grep -Ec '^[0-9a-f]+(\.exe)?$' || true; }
metas6() { ls "$CAS6/testmeta" | grep -Ec '\.tsv$' || true; }
[ "$(bins6)" = 2 ] && [ "$(metas6)" = 2 ] || fail "paused run: expected 2 published binaries and testmeta, got $(bins6) / $(metas6)"
# Job 3's real temporaries: its staged `testmeta` and its test SSA input.
printf '%s\n' "$TMPS6" | grep -q '^testmeta/.*\.tsv\.tmp\.' || fail "paused run: no staged testmeta ($TMPS6)"
printf '%s\n' "$TMPS6" | grep -q '^testbin/.*\.ssa\.tmp\.' || fail "paused run: no test SSA temporary ($TMPS6)"
age_all "$CAS6"
OUT="$(PION_CACHE_DIR="$CAS6" "$PIONC" cache pack-ci --max-mb 0 --json)"
PR="$(PION_CACHE_DIR="$CAS6" "$PIONC" cache prune --json)"
for f in $TMPS6; do
  [ -e "$CAS6/$f" ] || fail "pack-ci/prune removed $f of a live run: $OUT / $PR"
done
[ "$(bins6)" = 2 ] && [ "$(metas6)" = 2 ] || fail "pack-ci --max-mb 0 evicted a live run's published artifacts ($(bins6) binaries, $(metas6) testmeta): $OUT"
kill -9 "$TPID"
set +e
wait "$TPID"
RC6=$?
set -e
write_fifo "$S6/go" stop
[ "$RC6" = 137 ] || fail "killed run: pionc exited $RC6, not by SIGKILL"
[ "$(bins6)" = 2 ] && [ "$(metas6)" = 2 ] || fail "killed run: job 3 left a finished file ($(bins6) binaries, $(metas6) testmeta)"
OUT="$(PION_CACHE_DIR="$CAS6" "$PIONC" cache pack-ci --json)"
for f in $TMPS6; do
  [ ! -e "$CAS6/$f" ] || fail "pack-ci kept $f once its run was gone"
done
[ "$(grep -c '^testmeta:' "$CAS6/index.tsv")" = 2 ] || fail "killed run: testmeta rows: $(grep '^testmeta:' "$CAS6/index.tsv")"
age_all "$CAS6"
# Same `CC` (the binaries' keys carry the linker's identity); link 3 is past.
TR6="$(PION_NO_ELF_LINK=1 T6="$S6" T6_CC="${CC:-cc}" CC="$S6/cc" PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS6" "$PIONC" test --jobs 1 --json "$W6" 2>&1)"
printf '%s\n' "$TR6" | grep -q '"passed":3' || fail "rerun after kill: $TR6"
[ "$(printf '%s\n' "$TR6" | grep -c '^\[cas\] testmeta=t[0-9]* HIT')" = 2 ] || fail "rerun after kill: testmeta hits: $TR6"
[ "$(printf '%s\n' "$TR6" | grep -c '^\[cas\] test=t[0-9]* MISS')" = 1 ] || fail "rerun after kill: job 3 alone builds: $TR6"
OUT="$(PION_CACHE_DIR="$CAS6" "$PIONC" cache pack-ci --json)"
jassert "$OUT" 'd["adopted_index_rows"] == 0' "index matches the artifacts after the rerun"
OUT="$(PION_CACHE_DIR="$CAS6" "$PIONC" cache prune --json)"
jassert "$OUT" 'd["orphans_removed"] == 0' "prune keeps adopted artifacts"
echo "killed run: 2 of 3 jobs kept (binary + testmeta), live temporaries kept (also from a pack-ci that started first), rerun hit them"
# 6b. A cached binary (bin HIT) whose `testmeta` is gone gets it back at once,
#     naming its test object (`testbin/<okey>.o`), even when the run is then
#     killed before its pool ends: t1 and t2 HIT their binaries, t3 (edited)
#     is held at its link and the run killed.
rm -f "$CAS6"/testmeta/*.tsv
printf 'pub fn f() -> Int {\n  3 + 0\n}\n' > "$W6/t3/src/lib.pion"
echo 2 > "$S6/links"
PION_NO_ELF_LINK=1 T6="$S6" T6_CC="${CC:-cc}" CC="$S6/cc" PION_CACHE_DIR="$CAS6" "$PIONC" test --jobs 1 --json "$W6" > "$TMP_DIR/t6b.out" 2>&1 &
TPID=$!
wait_fifo "$S6/ready" "$TPID" || {
  kill -9 "$TPID" 2>/dev/null || true
  wait "$TPID" 2>/dev/null || true
  cat "$TMP_DIR/t6b.out" >&2
  fail "6b: no pause at t3's link"
}
kill -9 "$TPID"
set +e
wait "$TPID"
RC6=$?
set -e
write_fifo "$S6/go" stop
[ "$RC6" = 137 ] || fail "6b: pionc exited $RC6, not by SIGKILL"
python3 -S - "$CAS6" <<'PY' || fail "6b: a testmeta written on a binary HIT does not name its test object"
import os, sys
cas = sys.argv[1]
metas = [f for f in os.listdir(os.path.join(cas, "testmeta")) if f.endswith(".tsv")]
assert len(metas) == 2, metas
for m in metas:
    okey = open(os.path.join(cas, "testmeta", m)).read().split("\n", 1)[0].removeprefix("testmeta-v2 ")
    assert os.path.isfile(os.path.join(cas, "testbin", okey + ".o")), (m, okey)
PY
echo "killed run after binary HITs: each testmeta written at once names its test object"


CAS6P="$TMP_DIR/cas6p"
mkdir -p "$CAS6P/sig" "$CAS6P/obj" "$CAS6P/testbin" "$CAS6P/bin"
# A package stem that merely contains `.s.` names an artifact, not a temporary.
printf 'x' > "$CAS6P/bin/my.s.lib_0123456789abcdef"
H6="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
: > "$CAS6P/sig/p$H6.pionsig"
printf 'x' > "$CAS6P/sig/$H6.pionsig"
printf 'x' > "$CAS6P/testbin/uctmp_$H6"
age_all "$CAS6P"
OUT="$(PION_CACHE_DIR="$CAS6P" "$PIONC" cache pack-ci --json)"
jassert "$OUT" 'd["adopted_index_rows"] == 3 and d["removed_files"] >= 1' "an empty .pionsig, a 1-byte one and a binary adopted, the uctmp_ link swept by pack-ci"
grep -q "^p$H6	0	" "$CAS6P/index.tsv" && grep -q '^nativebin:my\.s\.lib_0123456789abcdef	' "$CAS6P/index.tsv" && ! grep -q '^testbin:' "$CAS6P/index.tsv" || fail "adopted rows: $(cat "$CAS6P/index.tsv")"
[ -f "$CAS6P/sig/p$H6.pionsig" ] && [ ! -e "$CAS6P/testbin/uctmp_$H6" ] || fail "pack-ci: empty .pionsig swept or uctmp_ link kept"
printf 'x' > "$CAS6P/testbin/uctmp_$H6"
age_all "$CAS6P"
OUT="$(PION_CACHE_DIR="$CAS6P" "$PIONC" cache prune --json)"
jassert "$OUT" 'd["orphans_removed"] == 1' "prune sweeps only the uctmp_ link"
[ -f "$CAS6P/sig/p$H6.pionsig" ] && [ ! -e "$CAS6P/testbin/uctmp_$H6" ] || fail "empty .pionsig swept or uctmp_ link kept"
# The rest of a partly adopted key: re-sized on the next pass, so the budget sees it.
python3 -S -c 'import sys; open(sys.argv[1], "wb").write(b"o" * 2097152)' "$CAS6P/obj/$H6.o"
OUT="$(PION_CACHE_MAX_MB=1 PION_CACHE_DIR="$CAS6P" "$PIONC" cache prune --json)"
[ ! -e "$CAS6P/obj/$H6.o" ] || fail "a 2 MiB file of a partly adopted key escaped a 1 MB budget: $OUT"
# (A single-file Wasm32 binary keeps its own `nativebin:` key when its index is
# lost: section 2 adopts the `wz` build back row for row.)
# `pionc doctor --target` probes the C compiler in a private directory whose name
# no sweep takes for a transient: a pack-ci that runs while a probe is held
# (wrapper `CC`, FIFO) cannot change the result.
HT="$(PION_CACHE_DIR="$TMP_DIR/cas6d" "$PIONC" doctor --json | python3 -S -c 'import json, sys; print(json.load(sys.stdin)["host_target"])')"
RT0="$(PION_CACHE_DIR="$TMP_DIR/cas6d" "$PIONC" doctor --json --target "$HT" | python3 -S -c 'import json, sys; print(json.load(sys.stdin)["targets"][0]["rt_cflags"])')"
S6D="$TMP_DIR/s6d"
mkdir -p "$S6D"
mkfifo "$S6D/ready" "$S6D/go"
wf > "$S6D/cc" <<'CCEOF'
#!/bin/sh
for a in "$@"; do
  case "$a" in
    */probe.c)
      if [ ! -e "$T6D/held" ]; then
        : > "$T6D/held"
        python3 -S "$FIFO_WRITER" "$T6D/ready" ready || exit 1
        read -r go < "$T6D/go"
      fi
      ;;
  esac
done
exec "$T6D_CC" "$@"
CCEOF
chmod +x "$S6D/cc"
# Worst case: `TMPDIR` is the CAS root itself, so the probe directory sits right
# where pack-ci reaps transients; its name is no transient shape.
mkdir -p "$TMP_DIR/cas6d"
TMPDIR="$TMP_DIR/cas6d" T6D="$S6D" T6D_CC="${CC:-cc}" CC="$S6D/cc" PION_CACHE_DIR="$TMP_DIR/cas6d" "$PIONC" doctor --json --target "$HT" > "$TMP_DIR/d6.out" 2>&1 &
DPID=$!
wait_fifo "$S6D/ready" "$DPID" || fail "doctor: no C probe held: $(cat "$TMP_DIR/d6.out")"
[ -z "$(ls -A "$TMP_DIR/cas6d/obj" 2>/dev/null)" ] || fail "doctor probes inside the CAS: $(ls -A "$TMP_DIR/cas6d/obj")"
PION_CACHE_DIR="$TMP_DIR/cas6d" "$PIONC" cache pack-ci --json > /dev/null
write_fifo "$S6D/go" go
wait "$DPID" || fail "doctor failed: $(cat "$TMP_DIR/d6.out")"
RT1="$(python3 -S -c 'import json, sys; print(json.load(open(sys.argv[1]))["targets"][0]["rt_cflags"])' "$TMP_DIR/d6.out")"
[ "$RT1" = "$RT0" ] || fail "doctor probed other flags across a concurrent pack-ci: $RT0 -> $RT1"

# `prune` removes a transient only once it is 10 min old (pack-ci at once).
CAS6T="$TMP_DIR/cas6t"
mkdir -p "$CAS6T/obj"
printf 'x' > "$CAS6T/obj/young.o.tmp.1796000000000_0123456789ab"
printf 'x' > "$CAS6T/obj/old.o.tmp.1796000000000_0123456789ab"
python3 -S -c 'import os, sys, time; t = time.time(); os.utime(sys.argv[1], (t - 120, t - 120)); os.utime(sys.argv[2], (t - 660, t - 660))' "$CAS6T/obj/young.o.tmp.1796000000000_0123456789ab" "$CAS6T/obj/old.o.tmp.1796000000000_0123456789ab"
PION_CACHE_DIR="$CAS6T" "$PIONC" cache prune --json > /dev/null
[ -e "$CAS6T/obj/young.o.tmp.1796000000000_0123456789ab" ] && [ ! -e "$CAS6T/obj/old.o.tmp.1796000000000_0123456789ab" ] || fail "prune: a 2-min-old transient must stay and an 11-min-old one go: $(ls -A "$CAS6T/obj")"
# Package names that merely contain a temporary-looking part are artifacts: their
# binaries survive the end-of-run sweep, pack-ci and prune, rows included (one
# real build; the other names as binaries a run left without rows).
CAS6N="$TMP_DIR/cas6n"
mkdir -p "$TMP_DIR/n6/report.tmp.old"
printf '[package]\nname = "report.tmp.old"\nversion = "0.1.0"\n' > "$TMP_DIR/n6/report.tmp.old/pion.toml"
printf 'pub fn main() -> Int {\n  0\n}\n' > "$TMP_DIR/n6/report.tmp.old/main.pion"
PION_CACHE_DIR="$CAS6N" "$PIONC" build "$TMP_DIR/n6/report.tmp.old" > /dev/null
for pn in a.s.b x.ssa.y p.tmp.1700000000000_0123456789ab; do
  printf 'b' > "$CAS6N/bin/${pn}_0123456789abcdef"
done
age_all "$CAS6N"
PION_CACHE_DIR="$CAS6N" "$PIONC" cache pack-ci --json > /dev/null
PION_CACHE_DIR="$CAS6N" "$PIONC" cache prune --json > /dev/null
for pn in report.tmp.old a.s.b x.ssa.y p.tmp.1700000000000_0123456789ab; do
  [ "$(ls "$CAS6N/bin" | grep -cF "${pn}_")" -ge 1 ] || fail "the binary of package $pn was removed: $(ls -A "$CAS6N/bin")"
  grep -qF "nativebin:${pn}_" "$CAS6N/index.tsv" || fail "the row of package $pn was dropped"
done
# Ghost rows (files long gone) leave the index once every bucket their key can
# hold files in was listed, so they never push a real file out of the budget;
# a row is left untouched (bytes included) while one of those buckets cannot
# be listed.
ghost_case() { # ghost_case <dir> <indexed: 1|0>
  mkdir -p "$1/testbin"
  python3 -S - "$1" "$2" <<'PY'
import os, sys, time
cas, indexed = sys.argv[1], sys.argv[2] == "1"
real = "a" * 64 + ".o"
rp = os.path.join(cas, "testbin", real)
open(rp, "wb").write(b"r" * 204800)
# The real object is the older one (a restored cache), so a 2 MiB ghost row
# counted in the total makes LRU evict it first.
old = time.time() - 3600
os.utime(rp, (old, old))
now = int(time.time() * 1000)
rows = ["testbin:%s.o\t2097152\t%d\n" % ("b" * 64, now)]
if indexed:
    rows.append("testbin:%s\t204800\t%d\n" % (real, int(old * 1000)))
open(os.path.join(cas, "index.tsv"), "w").write("".join(rows))
PY
  OUT="$(PION_CACHE_MAX_MB=1 PION_CACHE_DIR="$1" "$PIONC" cache prune --json)"
  [ -f "$1/testbin/$(printf 'a%.0s' $(seq 64)).o" ] || fail "ghost row pushed a real object out (indexed=$2): $OUT"
  ! grep -q "^testbin:bbbb" "$1/index.tsv" || fail "ghost row kept (indexed=$2): $(cat "$1/index.tsv")"
  jassert "$OUT" 'd["after_bytes"] == 204800' "after_bytes equals the bytes on disk (indexed=$2)"
}
ghost_case "$TMP_DIR/cas6g1" 1
ghost_case "$TMP_DIR/cas6g2" 0
CAS6B="$TMP_DIR/cas6b"
mkdir -p "$CAS6B/sig" "$CAS6B/obj"
printf 'k' > "$CAS6B/sig/$H6.pionsig"
printf "%s\t999\t1\n" "$H6" > "$CAS6B/index.tsv"
chmod 000 "$CAS6B/obj"
OUT="$(PION_CACHE_DIR="$CAS6B" "$PIONC" cache pack-ci --json)" || true
chmod 755 "$CAS6B/obj"
grep -q "^$H6	999	" "$CAS6B/index.tsv" || fail "a row with an unlistable bucket was rewritten: $(cat "$CAS6B/index.tsv")"
# A bucket that lists but whose entries cannot be stat'ed (no search permission)
# was not enumerated either: both rows stay exactly as they were.
CAS6S="$TMP_DIR/cas6s"
mkdir -p "$CAS6S/obj" "$CAS6S/sig"
K6A="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
K6B="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
python3 -S -c 'import sys; [open(p, "wb").write(b"o" * 999) for p in sys.argv[1:3]]; open(sys.argv[3], "wb").write(b"s")' "$CAS6S/obj/$K6A.o" "$CAS6S/obj/$K6B.o" "$CAS6S/sig/$K6B.pionsig"
printf '%s\t999\t1\n%s\t1000\t1\n' "$K6A" "$K6B" > "$CAS6S/index.tsv"
chmod 444 "$CAS6S/obj"
OUT="$(PION_CACHE_DIR="$CAS6S" "$PIONC" cache prune --json)"
chmod 755 "$CAS6S/obj"
grep -q "^$K6A	999	" "$CAS6S/index.tsv" && grep -q "^$K6B	1000	" "$CAS6S/index.tsv" || fail "rows of a bucket whose entries cannot be stat'ed changed: $(cat "$CAS6S/index.tsv") / $OUT"
rm -f "$CAS6B/sig/$H6.pionsig"
printf 'o' > "$CAS6B/obj/$H6.o"
OUT="$(PION_CACHE_DIR="$CAS6B" "$PIONC" cache pack-ci --json)"
grep -q "^$H6	1	" "$CAS6B/index.tsv" || fail "a bare key whose sig/ is empty but obj/ holds its object lost its row: $(cat "$CAS6B/index.tsv")"
echo "[PASS] killed pools keep their progress; adoption by file ownership and format"

# ---------------------------------------------------------------------------
# 7. Global LRU budget + workspace `pionc test` (cstub + dep) `--used-since`
#    warm-hit timestamp refresh completeness:
#    (7a) Under budget (`total <= max_bytes`) with `testbin > 30%`: post-run
#         eviction and `pack-ci --max-mb` both evict 0 entries -> 100% warm HIT.
#    (7b) Over budget with old dead `.o` + hot `testbin`: `pack-ci --max-mb`
#         evicts old dead `.o` first and preserves hot `testbin` -> 100% warm HIT.
#    (7c) Warm `pionc test` (with dep `.o`, `cstub_`/`cstub_dep_`, `testmeta:`,
#         `testbin:`) followed by `pack-ci --used-since <before warm>` drops
#         unused old entries and keeps 100% of the working set -> next
#         `pionc test` is 100% warm HIT (0 recompile, 0 relink).
# ---------------------------------------------------------------------------
WS7="$TMP_DIR/ws7"
CAS7="$TMP_DIR/cas7"
mkdir -p "$WS7/dep/src" "$WS7/dep/csrc" "$WS7/app/src" "$CAS7"
wf > "$WS7/dep/pion.toml" <<'EOF'
[package]
name = "dep7"
version = "0.1.0"

[link]
c_sources = ["csrc/dep7.c"]
EOF
wf > "$WS7/dep/csrc/dep7.h" <<'EOF'
#define DEP7_BASE 40
EOF
wf > "$WS7/dep/csrc/dep7.c" <<'EOF'
#include <stdint.h>
#include "dep7.h"
int64_t dep7_c_val(void) { return DEP7_BASE + 2; }
EOF
wf > "$WS7/dep/src/lib.pion" <<'EOF'
extern "C" fn dep7_c_val() -> Int64
pub fn dep7_num() -> Int64 { unsafe { dep7_c_val() } }
EOF
wf > "$WS7/app/pion.toml" <<'EOF'
[package]
name = "app7"
version = "0.1.0"

[dependencies]
dep7 = { path = "../dep" }
EOF
wf > "$WS7/app/src/lib.pion" <<'EOF'
import "dep7"
pub fn app7_num() -> Int64 { dep7::dep7_num() + 1L }
EOF
wf > "$WS7/app/src/app7_test.pion" <<'EOF'
test "app7_ok" { debug_assert(app7_num() == 43L, "app7_ok") }
EOF

# Cold run to populate dep7 (.o/sig/stub), cstub_ + cstub_dep_, testmeta:, testbin: (.o + exe).
PION_CACHE_DIR="$CAS7" "$PIONC" test "$WS7/app" --json > /dev/null

# (7a) Verify testbin share > 30% of max_bytes while total <= max_bytes ->
#      0 evictions on post-run `pionc test` (via PION_CACHE_MAX_KB) and on
#      `pack-ci --max-mb 1`.
BUDGET_KB="$(python3 -S - "$CAS7" <<'PY'
import math, os, sys
cas = sys.argv[1]
total = 0
bin_total = 0
with open(os.path.join(cas, "index.tsv")) as f:
    for line in f:
        line = line.strip()
        if not line:
            continue
        k, sz, _ = line.split("\t")
        sz_i = int(sz)
        total += sz_i
        if k.startswith(("nativebin:", "wasmbin:", "testbin:", "benchbin:")) and not k.endswith(".o"):
            bin_total += sz_i
assert total > 0 and bin_total > 0, f"empty cas7: total={total} bin={bin_total}"
budget_kb = math.ceil(total / 1024) + 8
assert total <= budget_kb * 1024, f"total {total} > budget {budget_kb * 1024}"
assert bin_total * 100 > budget_kb * 1024 * 30, f"expected testbin > 30% of budget_kb, got {bin_total}/{budget_kb * 1024}"
print(budget_kb)
PY
)"
BUDGET_MB=1
# Run warm test under PION_CACHE_MAX_KB=$BUDGET_KB (post-run eviction must evict 0).
T7A_ERR="$TMP_DIR/t7a.err"
PION_CAS_TRACE=1 PION_CACHE_MAX_KB="$BUDGET_KB" PION_CACHE_DIR="$CAS7" "$PIONC" test "$WS7/app" --json > /dev/null 2>"$T7A_ERR"
grep -q "testmeta=app7 HIT" "$T7A_ERR" || fail "7a: expected testmeta HIT: $(cat "$T7A_ERR")"
grep -q "test=app7 HIT bin=" "$T7A_ERR" || fail "7a: expected testbin HIT: $(cat "$T7A_ERR")"
grep -q "cstub=.*dep7.c HIT" "$T7A_ERR" || fail "7a: expected cstub HIT: $(cat "$T7A_ERR")"
grep -q "bins built=0" "$T7A_ERR" || fail "7a: expected bins built=0: $(cat "$T7A_ERR")"
! grep -q "MISS" "$T7A_ERR" || fail "7a: unexpected MISS: $(cat "$T7A_ERR")"

# Also verify `pack-ci --max-mb 1` with total <= 1 MB and bin_total > 30% (400 KB).
PAD_BIN="padbin0000000000000000000000000000000000000000000000000000000001"
python3 -S - "$CAS7" "$PAD_BIN" <<'PY'
import os, sys, time
cas, pb = sys.argv[1], sys.argv[2]
p = os.path.join(cas, "testbin", pb)
with open(p, "wb") as f:
    f.write(b"B" * 409600)
with open(os.path.join(cas, "index.tsv"), "a") as f:
    f.write(f"testbin:{pb}\t409600\t{int(time.time() * 1000)}\n")
PY
OUT7A="$(PION_CACHE_DIR="$CAS7" "$PIONC" cache pack-ci --max-mb "$BUDGET_MB" --json)"
jassert "$OUT7A" 'd["ok"] is True and d["evicted_entries"] == 0 and d["failed_evictions"] == 0' "7a: pack-ci under-budget (>30% bin) 0 evictions"
[ -f "$CAS7/testbin/$PAD_BIN" ] || fail "7a: pack-ci under-budget removed pad testbin"
# Remove pad entry before 7b/7c.
python3 -S - "$CAS7" "$PAD_BIN" <<'PY'
import os, sys
cas, pb = sys.argv[1], sys.argv[2]
os.remove(os.path.join(cas, "testbin", pb))
idx_p = os.path.join(cas, "index.tsv")
rows = [l for l in open(idx_p) if not l.startswith(f"testbin:{pb}\t")]
open(idx_p, "w").writelines(rows)
PY

T7A2_ERR="$TMP_DIR/t7a2.err"
PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS7" "$PIONC" test "$WS7/app" --json > /dev/null 2>"$T7A2_ERR"
grep -q "testmeta=app7 HIT" "$T7A2_ERR" && grep -q "test=app7 HIT bin=" "$T7A2_ERR" && grep -q "bins built=0" "$T7A2_ERR" || fail "7a: post-pack-ci warm test missed: $(cat "$T7A2_ERR")"

# (7b) Over budget with old dead `.o` + hot `testbin`: pack-ci --max-mb evicts old dead `.o`
#      first and preserves hot `testbin`, so the next `pionc test` is still 100% warm HIT.
DEAD_KEY="dead000000000000000000000000000000000000000000000000000000000001"
python3 -S - "$CAS7" "$DEAD_KEY" "$BUDGET_MB" <<'PY'
import os, sys
cas, dk, bmb = sys.argv[1], sys.argv[2], int(sys.argv[3])
sz = bmb * 1024 * 1024 + 65536
with open(os.path.join(cas, "obj", dk + ".o"), "wb") as f:
    f.write(b"D" * sz)
with open(os.path.join(cas, "index.tsv"), "a") as f:
    f.write(f"{dk}\t{sz}\t1000\n")
PY
OUT7B="$(PION_CACHE_DIR="$CAS7" "$PIONC" cache pack-ci --max-mb "$BUDGET_MB" --json)"
jassert "$OUT7B" 'd["ok"] is True and d["evicted_entries"] >= 1 and d["failed_evictions"] == 0' "7b: pack-ci over-budget evicted old dead .o"
[ ! -e "$CAS7/obj/$DEAD_KEY.o" ] || fail "7b: old dead .o was not evicted!"
T7B_ERR="$TMP_DIR/t7b.err"
PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS7" "$PIONC" test "$WS7/app" --json > /dev/null 2>"$T7B_ERR"
grep -q "testmeta=app7 HIT" "$T7B_ERR" || fail "7b: expected testmeta HIT after dead .o eviction: $(cat "$T7B_ERR")"
grep -q "test=app7 HIT bin=" "$T7B_ERR" || fail "7b: expected testbin HIT after dead .o eviction: $(cat "$T7B_ERR")"
grep -q "cstub=.*dep7.c HIT" "$T7B_ERR" || fail "7b: expected cstub HIT after dead .o eviction: $(cat "$T7B_ERR")"
grep -q "bins built=0" "$T7B_ERR" || fail "7b: expected bins built=0: $(cat "$T7B_ERR")"
! grep -q "MISS" "$T7B_ERR" || fail "7b: unexpected MISS after dead .o eviction: $(cat "$T7B_ERR")"

# (7c) Warm `pionc test` (with dep `.o`, `cstub_`/`cstub_dep_`, `testmeta:`, `testbin:`)
#      refreshes `last_access_ms` on every used entry so `pack-ci --used-since` keeps
#      100% of the working set and drops only stale unused entries.
STALE_KEY="stale00000000000000000000000000000000000000000000000000000000001"
CUT7="$(python3 -S - "$CAS7" "$STALE_KEY" <<'PY'
import os, sys, time
cas, sk = sys.argv[1], sys.argv[2]
now_s = int(time.time())
old_ms = (now_s - 120) * 1000
# Backdate every existing row in index.tsv by 120s and add an unrelated stale .o.
idx_p = os.path.join(cas, "index.tsv")
rows = []
with open(idx_p) as f:
    for line in f:
        line = line.strip()
        if not line:
            continue
        k, sz, _ = line.split("\t")
        rows.append(f"{k}\t{sz}\t{old_ms}\n")
with open(os.path.join(cas, "obj", sk + ".o"), "wb") as f:
    f.write(b"S" * 4096)
rows.append(f"{sk}\t4096\t{old_ms}\n")
with open(idx_p, "w") as f:
    f.writelines(rows)
# Cut is strictly after old_ms and strictly before the upcoming warm run.
print(now_s - 5)
PY
)"
T7C1_ERR="$TMP_DIR/t7c1.err"
PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS7" "$PIONC" test "$WS7/app" --json > /dev/null 2>"$T7C1_ERR"
grep -q "testmeta=app7 HIT" "$T7C1_ERR" && grep -q "test=app7 HIT bin=" "$T7C1_ERR" && grep -q "cstub=.*dep7.c HIT" "$T7C1_ERR" && grep -q "bins built=0" "$T7C1_ERR" || fail "7c: warm run 1 missed: $(cat "$T7C1_ERR")"

OUT7C="$(PION_CACHE_DIR="$CAS7" "$PIONC" cache pack-ci --used-since "$CUT7" --json)"
echo "pack-ci --used-since (workspace test+cstub+dep) -> $OUT7C"
jassert "$OUT7C" 'd["ok"] is True and d["working_set"]["removed_entries"] == 1 and d["working_set"]["kept_entries"] >= 5 and d["failed_evictions"] == 0' "7c: pack-ci --used-since kept all warm-hit entries and removed only stale entry"
[ ! -e "$CAS7/obj/$STALE_KEY.o" ] || fail "7c: stale unused .o was not removed by --used-since"

T7C2_ERR="$TMP_DIR/t7c2.err"
PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS7" "$PIONC" test "$WS7/app" --json > /dev/null 2>"$T7C2_ERR"
grep -q "testmeta=app7 HIT" "$T7C2_ERR" || fail "7c: post---used-since testmeta missed: $(cat "$T7C2_ERR")"
grep -q "test=app7 HIT bin=" "$T7C2_ERR" || fail "7c: post---used-since testbin missed: $(cat "$T7C2_ERR")"
grep -q "cstub=.*dep7.c HIT" "$T7C2_ERR" || fail "7c: post---used-since cstub missed: $(cat "$T7C2_ERR")"
grep -q "bins built=0" "$T7C2_ERR" || fail "7c: post---used-since rebuilt bins: $(cat "$T7C2_ERR")"
! grep -q "MISS" "$T7C2_ERR" || fail "7c: post---used-since had unexpected MISS: $(cat "$T7C2_ERR")"

# (7d) Unadoptable orphans (e.g. `testbin/uctmp_<64hex>`) are swept by `pack-ci`
#      even without `--drop-testbin`, leaving no `inflight/.last_sweep`.
UCTMP_NAME="uctmp_0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
mkdir -p "$CAS7/testbin" "$CAS7/inflight"
printf 'x' > "$CAS7/testbin/$UCTMP_NAME"
printf '' > "$CAS7/inflight/.last_sweep"
OUT7D="$(PION_CACHE_DIR="$CAS7" "$PIONC" cache pack-ci --max-mb 100 --json)"
jassert "$OUT7D" 'd["ok"] is True and d["removed_files"] >= 1 and d["failed_evictions"] == 0' "7d: pack-ci without --drop-testbin swept unadoptable uctmp"
[ ! -e "$CAS7/testbin/$UCTMP_NAME" ] || fail "7d: testbin/$UCTMP_NAME survived pack-ci --max-mb 100!"
[ ! -e "$CAS7/inflight/.last_sweep" ] || fail "7d: inflight/.last_sweep survived pack-ci!"

# (7e) Mid-sweep peer arrival: `pack-ci` starts with only a dead (unlocked)
#      pin in `pins/` (so Step 0 reaps it, takes `quiescent=true` and passes
#      `grace_ms=0`), then a peer acquires a live pin lock (without pinning the
#      orphan) after Step 0 unlocks `index.tsv.lock` and before Phase 2 reaches
#      the `testbin/` batch (`obj/` precedes `testbin/` in 64-file batches).
#      Phase 2 must recompute `batch_grace=60000` under `index.tsv.lock` so the
#      fresh (<60s) `testbin/uctmp_*` survives; releasing the peer lock lets the
#      next `pack-ci` sweep it immediately.
#      Synchronization, not timing: Step 0 removes `pins/stale_7e.pin.lock` only
#      while it holds `index.tsv.lock`, so once that file is gone a blocking
#      `flock` on `index.tsv.lock` can never be taken before Step 0 and is
#      granted no later than Step 0's unlock, while Phase 2 waits for it.
CAS7E="$TMP_DIR/cas7e"
UCTMP_LIVE="uctmp_fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210"
python3 -S - "$CAS7E" "$PIONC" "$UCTMP_LIVE" <<'PY'
import fcntl, json, os, shutil, subprocess, sys, time
cas, pionc, uctmp = sys.argv[1], sys.argv[2], sys.argv[3]
env = os.environ.copy()
env["PION_CACHE_DIR"] = cas

intervened = False
for n_old in (512, 2048, 8192):
    shutil.rmtree(cas, ignore_errors=True)
    os.makedirs(os.path.join(cas, "obj"), exist_ok=True)
    os.makedirs(os.path.join(cas, "testbin"), exist_ok=True)
    os.makedirs(os.path.join(cas, "pins"), exist_ok=True)
    old_t = time.time() - 120
    for i in range(n_old):
        p = os.path.join(cas, "obj", f"old_7e_{i:04d}.o")
        open(p, "wb").close()
        os.utime(p, (old_t, old_t))
    up = os.path.join(cas, "testbin", uctmp)
    with open(up, "wb") as f:
        f.write(b"x")
    # A dead peer session: nobody holds its lock, so Step 0 reaps both files
    # under `index.tsv.lock` and still counts zero live pins.
    stale_pin_lock = os.path.join(cas, "pins", "stale_7e.pin.lock")
    open(os.path.join(cas, "pins", "stale_7e.pin"), "wb").close()
    open(stale_pin_lock, "wb").close()
    stamp = os.path.join(cas, ".last_orphan_sweep")
    idx_fd = os.open(os.path.join(cas, "index.tsv.lock"), os.O_CREAT | os.O_RDWR, 0o600)
    peer_fd = -1
    proc = subprocess.Popen(
        [pionc, "cache", "pack-ci", "--max-mb", "100", "--json"],
        env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
    )
    deadline = time.time() + 30
    try:
        while os.path.exists(stale_pin_lock) and not os.path.exists(stamp):
            if proc.poll() is not None or time.time() > deadline:
                break
            time.sleep(0.0005)
        if not os.path.exists(stale_pin_lock) or os.path.exists(stamp):
            # Step 0 holds (or held) `index.tsv.lock`: queue behind it; Phase 2
            # then waits for us before its first batch.
            fcntl.flock(idx_fd, fcntl.LOCK_EX)
            # `.last_orphan_sweep` is written after Step 0 unlocks and before
            # Phase 2 locks, without `index.tsv.lock`.
            while not os.path.exists(stamp):
                if proc.poll() is not None or time.time() > deadline:
                    break
                time.sleep(0.0005)
            still_before_testbin = os.path.exists(stamp) and os.path.isfile(up)
            if still_before_testbin:
                # Step 0 removed the emptied `pins/`.
                os.makedirs(os.path.join(cas, "pins"), exist_ok=True)
                with open(os.path.join(cas, "pins", "peer_live_7e.pin"), "w") as f:
                    f.write("unrelated_peer_key\n")
                peer_fd = os.open(os.path.join(cas, "pins", "peer_live_7e.pin.lock"), os.O_CREAT | os.O_RDWR, 0o600)
                fcntl.flock(peer_fd, fcntl.LOCK_EX)
                intervened = True
    finally:
        fcntl.flock(idx_fd, fcntl.LOCK_UN)
        os.close(idx_fd)
    out, err = proc.communicate(timeout=30)
    assert proc.returncode == 0, f"7e: pack-ci failed rc={proc.returncode}: {err}"
    d1 = json.loads(out)
    assert d1["ok"] is True and d1["failed_evictions"] == 0, d1
    if intervened:
        try:
            assert os.path.isfile(up), f"7e: fresh uctmp was swept despite mid-sweep peer lock: {d1}"
            assert not os.path.exists(os.path.join(cas, "obj", "old_7e_0000.o")), f"7e: old obj orphan not swept: {d1}"
            assert not os.path.exists(stale_pin_lock), f"7e: dead pin lock not reaped: {d1}"
        finally:
            fcntl.flock(peer_fd, fcntl.LOCK_UN)
            os.close(peer_fd)
        break
    print(f"7e: no intervention with {n_old} old objects, retrying", file=sys.stderr)
assert intervened, "7e: failed to intervene between Step 0 unlock and Phase 2 testbin batch"
r2 = subprocess.run([pionc, "cache", "pack-ci", "--max-mb", "100", "--json"], env=env, capture_output=True, text=True, check=True)
d2 = json.loads(r2.stdout)
assert d2["ok"] is True and d2["removed_files"] >= 1 and d2["failed_evictions"] == 0, d2
assert not os.path.exists(up), f"7e: uctmp survived pack-ci after peer released lock: {d2}"
PY
echo "[PASS] global LRU budget + workspace test/cstub/dep --used-since warm-hit completeness + uctmp orphan sweep"

# (7f) `pack-ci --max-mb` cascades dangling `obj/<uk>.objs` (`objs-v2`) manifests
#      when a referenced chunk is evicted by LRU, preserves sidecars on `uk`,
#      and leaves unrelated manifests untouched.
CAS7F="$TMP_DIR/cas7f"
python3 -S - "$PIONC" "$CAS7F" <<'PY'
import hashlib, json, os, subprocess, sys, time

pionc, cas = sys.argv[1], sys.argv[2]
os.makedirs(os.path.join(cas, "obj"), exist_ok=True)
os.makedirs(os.path.join(cas, "ssa"), exist_ok=True)

def h(s):
    return hashlib.sha256(s.encode()).hexdigest()

def write_obj(k, data, reach=b"r"):
    with open(os.path.join(cas, "obj", k + ".o"), "wb") as f:
        f.write(data)
    with open(os.path.join(cas, "ssa", k + ".reach"), "wb") as f:
        f.write(reach)

def write_manifest(uk, items):
    body = "".join(f"{k}\t{len(data)}\t{hashlib.sha256(data).hexdigest()}\n" for k, data in items)
    csum = h(f"objs-v2|{uk}|{body}")
    txt = f"objs-v2\t{uk}\t{csum}\n{body}".encode()
    with open(os.path.join(cas, "obj", uk + ".objs"), "wb") as f:
        f.write(txt)
    return len(txt)

ck1, ck2, ck_other = h("7f-ck1"), h("7f-ck2"), h("7f-ck-other")
uk, uk_deps, uk_other = h("7f-uk"), h("7f-uk-deps"), h("7f-uk-other")
p1 = b"A" * 1100000
p2 = b"B" * 128
po = b"C" * 128
deps = b"dep-kept-7f"
write_obj(ck1, p1)
write_obj(ck2, p2)
write_obj(ck_other, po)
m1 = write_manifest(uk, [(ck1, p1), (ck2, p2)])
m2 = write_manifest(uk_deps, [(ck1, p1), (ck2, p2)])
m3 = write_manifest(uk_other, [(ck_other, po)])
with open(os.path.join(cas, "obj", uk_deps + ".deps"), "wb") as f:
    f.write(deps)

now_ms = int(time.time() * 1000)
with open(os.path.join(cas, "index.tsv"), "w") as f:
    f.write(f"{ck1}\t{len(p1) + 1}\t1000\n")
    f.write(f"{ck2}\t{len(p2) + 1}\t{now_ms}\n")
    f.write(f"{ck_other}\t{len(po) + 1}\t{now_ms}\n")
    f.write(f"{uk}\t{m1}\t{now_ms}\n")
    f.write(f"{uk_deps}\t{m2 + len(deps)}\t{now_ms}\n")
    f.write(f"{uk_other}\t{m3}\t{now_ms}\n")

env = os.environ.copy()
env["PION_CACHE_DIR"] = cas
r = subprocess.run([pionc, "cache", "pack-ci", "--max-mb", "1", "--json"], env=env, capture_output=True, text=True, check=True)
d = json.loads(r.stdout)
assert d["ok"] is True and d["failed_evictions"] == 0, d
assert d["evicted_entries"] == 2, f"7f: expected ck1 + uk evicted, got {d}"
assert not os.path.exists(os.path.join(cas, "obj", ck1 + ".o")), "7f: ck1.o survived"
assert not os.path.exists(os.path.join(cas, "ssa", ck1 + ".reach")), "7f: ck1.reach survived"
assert not os.path.exists(os.path.join(cas, "obj", uk + ".objs")), "7f: dangling uk.objs survived"
assert not os.path.exists(os.path.join(cas, "obj", uk_deps + ".objs")), "7f: dangling uk_deps.objs survived"
assert os.path.isfile(os.path.join(cas, "obj", uk_deps + ".deps")), "7f: uk_deps.deps was lost"
assert os.path.isfile(os.path.join(cas, "obj", ck2 + ".o")), "7f: ck2.o was lost"
assert os.path.isfile(os.path.join(cas, "obj", uk_other + ".objs")), "7f: unrelated uk_other.objs was lost"

rows = {}
with open(os.path.join(cas, "index.tsv")) as f:
    for line in f:
        k, sz, ts = line.strip().split("\t")
        rows[k] = int(sz)
assert ck1 not in rows and uk not in rows, f"7f: stale rows left in index.tsv: {rows}"
assert uk_deps in rows and rows[uk_deps] == len(deps), f"7f: wrong uk_deps bytes: {rows}"
assert ck2 in rows and ck_other in rows and uk_other in rows, f"7f: missing live rows: {rows}"
PY
echo "[PASS] pack-ci --max-mb cascades dangling .objs manifests"

}

e2e_pair keys_and_locks profile_and_reap
echo "[SUMMARY] cache_pack_ci_and_key: cache key + pack-ci (default, drop flags, max-mb, live pin, locks, .syms kept, used-since, killed-run adoption, global LRU + test/cstub warm-hit refresh) passed"
