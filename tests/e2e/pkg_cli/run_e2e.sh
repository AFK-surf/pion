#!/bin/sh
# Offline end-to-end test of `pionc add` / `pionc update` / `pionc search` against
# real git registries built from local repositories:
#   pionc init -> add --registry (v1) -> test -> index moves to v2 -> update -> test,
# plus `add --path` / `add --git`, idempotent re-add, error paths, `search` over a
# `catalog.json` registry and a legacy `index/` one (UTF-8, ANSI, AND, category,
# ranking, offline / TTL / stale, source priority, cache keys, invalid catalogs,
# option injection), and zero bytes written into the source tree. Everything lives
# in a temp dir with its own PION_CACHE_DIR; PION_REGISTRY=off keeps the default
# (network) registry out of reach, so nothing here goes online.
# usage: sh tests/e2e/pkg_cli/run_e2e.sh <pionc>
set -eu
PIONC=$(CDPATH= cd -- "$(dirname -- "$1")" && pwd)/$(basename -- "$1")
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
export PION_QBE="${PION_QBE:-$ROOT_DIR/out/qbe}"
export PION_RT_LIB="${PION_RT_LIB:-$ROOT_DIR/out/libpionrt.a}"
if git -C "$ROOT_DIR" rev-parse --git-dir >/dev/null 2>&1; then
  tree_state() { git -C "$ROOT_DIR" status --porcelain --untracked-files=all; }
else # a synced copy without .git: compare a listing of every file instead
  tree_state() { (cd "$ROOT_DIR" && find . -path ./out -prune -o -path ./compiler/_build -prune -o -type f -print | LC_ALL=C sort); }
fi
TREE_BEFORE=$(tree_state)
W=$(mktemp -d)
GROUP_PIDS=""
cleanup() {
  for P in $GROUP_PIDS; do
    kill "$P" 2>/dev/null || true
    wait "$P" 2>/dev/null || true
  done
  chmod -R u+w "$W" 2>/dev/null || true
  rm -rf "$W"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
unset PION_GIT_CACHE_DIR PION_DEP_CACHE_DIR
export PION_CACHE_DIR="$W/cache"
export PION_REGISTRY=off
G="git -c user.name=pion-e2e -c user.email=e2e@pion.invalid -c init.defaultBranch=main -c commit.gpgsign=false -c tag.gpgsign=false"

fail() { echo "FAIL: $*" >&2; exit 1; }
expect() { # expect <json> <needle> <what>
  printf '%s' "$1" | grep -q -- "$2" || fail "$3: expected $2 in $1"
}
detached_at() { # detached_at <mirror> <oid>: HEAD is detached and equals oid
  ! git --git-dir "$1" symbolic-ref --quiet HEAD >/dev/null 2>&1 && [ "$(git --git-dir "$1" rev-parse HEAD)" = "$2" ]
}
REAL_GIT=$(command -v git)
bounded() { if command -v timeout >/dev/null 2>&1; then timeout 120 "$@"; else "$@"; fi; }
lock_free() { # lock_free <file>: no process holds the exclusive flock on <file>
  python3 -S -c 'import fcntl, sys; f = open(sys.argv[1], "a"); fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)' "$1" 2>/dev/null
}
run_fail() { # run_fail <cmd...>: the command must exit exactly 1; prints its stdout
  set +e
  RF_OUT=$("$@")
  RF_EC=$?
  set -e
  [ "$RF_EC" = 1 ] || fail "expected exit 1, got $RF_EC: $* -> $RF_OUT"
  printf '%s' "$RF_OUT"
}
jcheck() { # jcheck <json> <python expr over d (output) and C (catalog fixture)> <what>
  printf '%s' "$1" | CATF="${CATF:-}" python3 -S -c '
import json, os, sys
d = json.loads(sys.stdin.buffer.read().decode("utf-8"))
C = json.load(open(os.environ["CATF"], encoding="utf-8")) if os.environ["CATF"] else None
names = [p["name"] for p in d.get("packages", [])]
if not eval(sys.argv[1]):
    sys.exit("assertion failed: %s\n%s" % (sys.argv[1], json.dumps(d, ensure_ascii=False)))
' "$2" || fail "$3"
}

# --- a library with two releases ---------------------------------------------
mkdir -p "$W/src/mylib/src"
cat > "$W/src/mylib/pion.toml" <<'T'
[package]
name = "mylib"
version = "1.0.0"
T
printf 'pub fn answer() -> Int {\n  1\n}\n' > "$W/src/mylib/src/lib.pion"
(cd "$W/src/mylib" && $G init -q && $G add -A && $G commit -q -m v1 && $G tag v1)
V1=$(git -C "$W/src/mylib" rev-parse HEAD)
printf 'pub fn answer() -> Int {\n  2\n}\n' > "$W/src/mylib/src/lib.pion"
(cd "$W/src/mylib" && $G commit -q -am v2 && $G tag v2)
V2=$(git -C "$W/src/mylib" rev-parse HEAD)
git clone -q --bare "$W/src/mylib" "$W/mylib.git"
LIB_URL="file://$W/mylib.git"

# --- a git-index registry pointing at v1 --------------------------------------
mkdir -p "$W/src/index/index"
printf 'name = "mylib"\nversion = "1.0.0"\ngit = "%s"\ntag = "v1"\n' "$LIB_URL" > "$W/src/index/index/mylib.toml"
(cd "$W/src/index" && $G init -q && $G add -A && $G commit -q -m "mylib 1.0.0")
git clone -q --bare "$W/src/index" "$W/index.git"
REG_URL="file://$W/index.git"

# The scenarios below form three independent groups (own registries, packages and
# cache each); they run concurrently, and every group must pass.
(
export PION_CACHE_DIR="$W/cache_g1"
# --- pionc init + add from the registry ---------------------------------------
"$PIONC" init --json "$W/app" > /dev/null
printf 'import "mylib"\n\n///|\ntest "mylib answer" {\n  debug_assert(mylib::answer() == 1, "v1 answer")\n}\n' > "$W/app/dep_test.pion"
OUT=$("$PIONC" add --json mylib --registry "$REG_URL" "$W/app")
echo "add (registry) -> $OUT"
expect "$OUT" '"ok":true' "add"
expect "$OUT" '"action":"add"' "add action"
expect "$OUT" '"source":"registry"' "add source"
expect "$OUT" "\"rev\":\"$V1\"" "add locks v1"
expect "$OUT" '"version":"1.0.0"' "add version"
grep -q "mylib = { git = \"$LIB_URL\", tag = \"v1\", version = \"1.0.0\", registry = \"$REG_URL\" }" "$W/app/pion.toml" || fail "pion.toml entry: $(cat "$W/app/pion.toml")"
grep -q "rev = \"$V1\"" "$W/app/pion.lock" || fail "pion.lock pins v1"
cp "$W/app/pion.toml" "$W/toml.1"
OUT=$("$PIONC" add --json mylib --registry "$REG_URL" "$W/app")
expect "$OUT" '"changed":false' "re-add is idempotent"
cmp -s "$W/app/pion.toml" "$W/toml.1" || fail "re-add rewrote pion.toml"

OUT=$("$PIONC" test --json "$W/app")
echo "test (v1) -> $OUT"
expect "$OUT" '"ok":true' "test v1"
expect "$OUT" '"name":"mylib answer","ok":true' "dep test v1"
expect "$OUT" '"failed":0' "test v1 failed=0"

# --- the registry index moves to v2; update re-resolves -----------------------
printf 'name = "mylib"\nversion = "2.0.0"\ngit = "%s"\ntag = "v2"\n' "$LIB_URL" > "$W/src/index/index/mylib.toml"
(cd "$W/src/index" && $G commit -q -am "mylib 2.0.0" && $G push -q "$W/index.git" main)
OUT=$("$PIONC" update --json "$W/app")
echo "update -> $OUT"
expect "$OUT" '"ok":true' "update"
expect "$OUT" '"action":"update"' "update action"
expect "$OUT" "\"name\":\"mylib\",\"ref\":\"tag:v2\",\"from\":\"$V1\",\"to\":\"$V2\",\"updated\":true" "update v1 -> v2"
grep -q 'tag = "v2", version = "2.0.0"' "$W/app/pion.toml" || fail "pion.toml now asks for v2"
grep -q "rev = \"$V2\"" "$W/app/pion.lock" || fail "pion.lock pins v2"

OUT=$("$PIONC" test --json "$W/app" || true)
expect "$OUT" '"name":"mylib answer","ok":false' "the v1 assertion fails against v2 (no stale test binary)"
sed 's/== 1, "v1 answer"/== 2, "v2 answer"/' "$W/app/dep_test.pion" > "$W/dep_test.tmp" && mv "$W/dep_test.tmp" "$W/app/dep_test.pion"
OUT=$("$PIONC" test --json "$W/app")
echo "test (v2) -> $OUT"
expect "$OUT" '"ok":true' "test v2"
expect "$OUT" '"failed":0' "test v2 failed=0"

OUT=$("$PIONC" update --json mylib "$W/app")
expect "$OUT" "\"to\":\"$V2\",\"updated\":false" "second update is a no-op"

# --- add --path and add --git -------------------------------------------------
"$PIONC" init --json "$W/util" > /dev/null
OUT=$("$PIONC" add --json util --path ../util "$W/app")
expect "$OUT" '"source":"path"' "add --path"
grep -q 'util = { path = "../util" }' "$W/app/pion.toml" || fail "path entry"
OUT=$(run_fail "$PIONC" add --json pinned --git "$LIB_URL" --tag v1 "$W/util")
expect "$OUT" '"ok":false' "add --git with a mismatched package name fails"
expect "$OUT" 'does not declare package `pinned`' "name mismatch message"
grep -q pinned "$W/util/pion.toml" && fail "failed add left pion.toml modified"
[ ! -f "$W/util/pion.lock" ] || fail "failed add left a pion.lock"
OUT=$("$PIONC" add --json mylib --git "$LIB_URL" --tag v2 "$W/util")
expect "$OUT" '"source":"git"' "add --git --tag"
expect "$OUT" "\"rev\":\"$V2\"" "add --git locks the tag's commit"
grep -q "mylib = { git = \"$LIB_URL\", tag = \"v2\" }" "$W/util/pion.toml" || fail "git entry"
OUT=$("$PIONC" test --json "$W/app")
expect "$OUT" '"ok":true' "workspace with path + registry deps tests green"

# --- registry from [registry] url / PION_REGISTRY, and error paths -------------
"$PIONC" init --json "$W/app2" > /dev/null
printf '\n[registry]\nurl = "%s"\n' "$REG_URL" >> "$W/app2/pion.toml"
OUT=$("$PIONC" add --json mylib "$W/app2")
expect "$OUT" "\"rev\":\"$V2\"" "add via [registry] url gets the current index entry"
"$PIONC" init --json "$W/app3" > /dev/null
OUT=$(PION_REGISTRY="$REG_URL" "$PIONC" add --json mylib "$W/app3")
expect "$OUT" '"ok":true' "add via PION_REGISTRY"
OUT=$(run_fail "$PIONC" add --json nosuch --registry "$REG_URL" "$W/app3")
expect "$OUT" '"ok":false' "unknown registry package"
expect "$OUT" 'not found in registry' "unknown registry package message"
OUT=$(run_fail "$PIONC" add --json other "$W/util")
expect "$OUT" 'no source for' "no registry configured"
expect "$OUT" '"code":"E_REGISTRY_DISABLED"' "PION_REGISTRY=off disables the default registry for add"
"$PIONC" init --json "$W/app4" > /dev/null
printf '\n[registry]\nurl = "../index.git"\n' >> "$W/app4/pion.toml"
OUT=$(cd "$W/src" && "$PIONC" add --json mylib "$W/app4")
expect "$OUT" '"ok":true' "a relative [registry] url resolves against the pion.toml directory, not PWD"
OUT=$(run_fail "$PIONC" add --json mylib --registry "-evil://x" "$W/app4")
expect "$OUT" '"code":"E_INVALID_ARGS"' "add refuses a registry starting with -"
OUT=$(run_fail "$PIONC" update --json util "$W/app")
expect "$OUT" 'path dependency' "update of a path dependency"

# --- pion.lock revs and direct git URLs are validated before any cache path ---
cp -R "$W/util" "$W/badlock"
sed 's/^rev = ".*"/rev = "..\/..\/x"/' "$W/util/pion.lock" > "$W/badlock/pion.lock"
OUT=$(run_fail sh -c '"$0" fetch --json "$1" 2>&1' "$PIONC" "$W/badlock")
expect "$OUT" 'full lowercase hex commit id' "a non-hex locked rev is rejected"
cp "$W/util/pion.toml" "$W/toml.util"
OUT=$(run_fail "$PIONC" add --json bad --git -bad "$W/util")
expect "$OUT" 'must not start with' "a direct git URL starting with - is refused"
cmp -s "$W/util/pion.toml" "$W/toml.util" || fail "refused add left pion.toml modified"
) > "$W/group1.log" 2>&1 &
GROUP_PIDS="$GROUP_PIDS $!"

(
export PION_CACHE_DIR="$W/cache_g2"
# --- pionc search over a catalog.json registry --------------------------------
mkdir -p "$W/src/cat/index"
: > "$W/src/cat/index/.gitkeep"
# `mylib` is installable for real (index/mylib.toml), the others only searchable.
printf 'name = "mylib"\nversion = "1.0.0"\ngit = "%s"\ntag = "v1"\n' "$LIB_URL" > "$W/src/cat/index/mylib.toml"
python3 -S - "$W/src/cat/catalog.json" <<'PY'
import json, sys
pk = lambda name, cat, summary, kw, deps=(), wasm=True, wf=True: {
    "name": name, "version": "0.1.0", "tag": name + "-v0.1.0", "subdir": "packages/" + name,
    "category": cat, "summary": summary, "keywords": list(kw), "deps": list(deps),
    "wasm32": wasm, "world_free": wf}
cat = {"schema_version": 1, "registry": "local", "package_count": 6, "packages": [
    pk("jsonpath", "query-lang", "RFC 9535 JSONPath queries", ["query", "路径"], ["regex"]),
    pk("crypto", "crypto-auth", "SHA-256 签名 and \"quoted\" \\ text", ["sha", "签名"], wasm=False),
    pk("json", "data-formats", "Strict JSON parser 严格解析器 with \"quotes\" and \\ backslash / and é \U0001f600 emoji", ["json", "解析", "parser"]),
    pk("evil", "misc", "red \u001b[31mALERT\u001b[0m tab\there csi\u009b2J bell\u0007 del\u007f", ["ansi", "esc"]),
    pk("json5", "data-formats", "JSON5 and JSONC", ["json", "config"], ["json"]),
    pk("mylib", "core-utils", "The e2e answer library", ["answer"]),
]}
# Raw UTF-8 throughout, except the emoji as a \u surrogate pair (both must decode).
text = json.dumps(cat, ensure_ascii=False, indent=2).replace("\U0001f600", "\\ud83d\\ude00")
open(sys.argv[1], "w", encoding="utf-8").write(text + "\n")
PY
(cd "$W/src/cat" && $G init -q && $G add -A && $G commit -q -m catalog)
git clone -q --bare "$W/src/cat" "$W/cat.git"
export CAT_URL="file://$W/cat.git"
export CATF="$W/src/cat/catalog.json"
OUT=$("$PIONC" search --json --registry "$CAT_URL" json)
echo "search json -> $OUT"
jcheck "$OUT" 'd["ok"] and d["format"] == "catalog" and d["stale"] is False and d["source"] == "flag" and d["registry"] == os.environ["CAT_URL"]' "search reads catalog.json via --registry (overriding PION_REGISTRY=off)"
jcheck "$OUT" 'names == ["json", "json5", "jsonpath"] and d["count"] == 3' "exact name, then name prefix, then by name"
jcheck "$OUT" '{k: v for k, v in d["packages"][0].items() if k != "installable"} == [p for p in C["packages"] if p["name"] == "json"][0]' "--json is lossless for UTF-8, quotes, backslashes and surrogate pairs"
jcheck "$OUT" 'all(p["installable"] is False for p in d["packages"])' "packages without index/<name>.toml are not installable"
OUT=$("$PIONC" search --json --registry "$CAT_URL" ANSI)
jcheck "$OUT" '[{k: v for k, v in p.items() if k != "installable"} for p in d["packages"]] == [p for p in C["packages"] if p["name"] == "evil"]' "control characters round-trip through --json escapes"
OUT=$("$PIONC" search --json --registry "$CAT_URL" json query)
jcheck "$OUT" 'names == ["jsonpath"]' "multi-word AND"
OUT=$("$PIONC" search --json --registry "$CAT_URL" "JSON 解析")
jcheck "$OUT" 'names == ["json"]' "ASCII case-insensitive + UTF-8 keyword"
OUT=$("$PIONC" search --json --registry "$CAT_URL" "$(printf 'json\013parser\014')")
jcheck "$OUT" 'names == ["json"]' "VT / FF split query words"
OUT=$("$PIONC" search --json --registry "$CAT_URL" 签名)
jcheck "$OUT" 'names == ["crypto"] and d["packages"][0]["wasm32"] is False' "UTF-8 query and false flags"
OUT=$("$PIONC" search --json --registry "$CAT_URL" --category DATA-formats json)
jcheck "$OUT" 'names == ["json", "json5"]' "--category is an exact, case-insensitive filter"
OUT=$("$PIONC" search --json --registry "$CAT_URL")
jcheck "$OUT" 'names == ["crypto", "evil", "json", "json5", "jsonpath", "mylib"]' "an empty query lists every package by name"
OUT=$("$PIONC" search --json --registry "$CAT_URL" nosuchthing)
jcheck "$OUT" 'd["ok"] and d["count"] == 0 and d["packages"] == []' "zero matches is success"
OUT=$("$PIONC" search --json --registry "$CAT_URL" -- json5)
jcheck "$OUT" 'names == ["json5"]' "words after -- are query words"
OUT=$("$PIONC" search --json --registry "$CAT_URL" -- --bogus)
jcheck "$OUT" 'd["ok"] and d["count"] == 0' "an option-like word after -- is a query word"
OUT=$("$PIONC" search --registry "$CAT_URL" ansi)
echo "search (human) -> $OUT"
printf '%s' "$OUT" | python3 -c 'import sys; b = sys.stdin.buffer.read(); sys.exit(any(c < 32 and c != 10 or c == 127 for c in b) or b"\xc2\x9b" in b)' || fail "human output carries control characters"
case "$OUT" in *"install:"*) fail "install hint for a package without index/<name>.toml: $OUT" ;; esac
"$PIONC" search --registry "$CAT_URL" nosuchthing > /dev/null || fail "zero matches exits 0 (human)"
OUT=$("$PIONC" search --registry "$CAT_URL" answer)
expect "$OUT" "install: pionc add mylib --registry $CAT_URL" "install hint for an installable package"
"$PIONC" init --json "$W/app6" > /dev/null
OUT=$("$PIONC" add --json mylib --registry "$CAT_URL" "$W/app6")
expect "$OUT" "\"rev\":\"$V1\"" "the hinted install command works"
git clone -q --bare "$W/src/cat" "$W/sp ace's.git"
OUT=$("$PIONC" search --registry "$W/sp ace's.git" answer)
expect "$OUT" "install: pionc add mylib --registry '$W/sp ace'\\\\''s.git'" "the hint shell-quotes the registry"

OUT=$(run_fail "$PIONC" search --json --bogus)
expect "$OUT" '"code":"E_INVALID_ARGS"' "unknown option"
OUT=$(run_fail "$PIONC" search --json --registry "$CAT_URL" --category)
expect "$OUT" '"code":"E_INVALID_ARGS"' "missing option value"
OUT=$(run_fail "$PIONC" search --json --registry "")
expect "$OUT" '"code":"E_INVALID_ARGS"' "empty --registry"
OUT=$(run_fail "$PIONC" search --json --offline --refresh --registry "$CAT_URL")
expect "$OUT" '"code":"E_INVALID_ARGS"' "--offline with --refresh"
OUT=$(run_fail "$PIONC" search --json --registry "-evil://x")
expect "$OUT" '"code":"E_INVALID_ARGS"' "a registry URL starting with - is refused"
OUT=$(run_fail env PION_REGISTRY="-evil://x" "$PIONC" search --json)
expect "$OUT" '"code":"E_INVALID_ARGS"' "a PION_REGISTRY starting with - is refused"
OUT=$(cd "$W/src" && run_fail env PION_REGISTRY=OFF "$PIONC" search --json)
expect "$OUT" '"code":"E_REGISTRY_DISABLED"' "PION_REGISTRY=OFF outside a project"
OUT=$(cd "$W/src" && run_fail env PION_REGISTRY=None "$PIONC" search --json)
expect "$OUT" '"code":"E_REGISTRY_DISABLED"' "PION_REGISTRY=None outside a project"
ERR=$(cd "$W/src" && { "$PIONC" search json 2>&1 >/dev/null && echo "ec=0" || echo "ec=$?"; })
expect "$ERR" 'error\[E_REGISTRY_DISABLED\]' "human-mode error carries the code"
expect "$ERR" 'ec=1' "human-mode error exits 1"
OUT=$(cd "$W/src" && PION_REGISTRY="$CAT_URL" "$PIONC" search --json json5)
jcheck "$OUT" 'd["source"] == "env" and names == ["json5"]' "PION_REGISTRY as the source"
OUT=$(run_fail "$PIONC" add --json mylib --registry "" "$W/app6")
expect "$OUT" '"code":"E_INVALID_ARGS"' "add --registry \"\" is refused"

# --- offline, TTL and stale fallback (own caches) -----------------------------
C2="$W/cache2"
OUT=$(run_fail env PION_CACHE_DIR="$C2" "$PIONC" search --json --offline --registry "$CAT_URL")
expect "$OUT" '"code":"E_REGISTRY_UNREACHABLE"' "--offline with a cold cache"
[ ! -e "$C2" ] || fail "--offline created $C2"
OUT=$(PION_CACHE_DIR="$C2" "$PIONC" search --json --registry "$CAT_URL" json5)
jcheck "$OUT" 'names == ["json5"]' "online warm-up"
OUT=$(PION_CACHE_DIR="$C2" "$PIONC" search --json --offline --registry "$CAT_URL" json5)
jcheck "$OUT" 'names == ["json5"] and d["stale"] is False' "--offline with a warm cache"
mv "$W/cat.git" "$W/cat.git.away"
OUT=$(PION_CACHE_DIR="$C2" "$PIONC" search --json --registry "$CAT_URL" json5)
jcheck "$OUT" 'names == ["json5"] and d["stale"] is False' "within the 10-minute TTL no fetch happens"
OUT=$(PION_CACHE_DIR="$C2" "$PIONC" search --json --refresh --registry "$CAT_URL" json5)
jcheck "$OUT" 'd["ok"] and names == ["json5"] and d["stale"] is True' "a failed --refresh falls back to the cached mirror as stale"
OUT=$(PION_CACHE_DIR="$C2" "$PIONC" search --refresh --registry "$CAT_URL" json5 2>&1 >/dev/null)
expect "$OUT" 'stale' "human mode warns about the stale index on stderr"
for M in "$C2"/registry/*.git; do printf '1\n' > "$M/.pion_last_fetch"; done
for N in 1 2; do
  OUT=$(PION_CACHE_DIR="$C2" "$PIONC" search --json --registry "$CAT_URL" json5)
  jcheck "$OUT" 'd["ok"] and d["stale"] is True' "expired stamp + failed refresh #$N stays stale (a failure never renews the stamp)"
done
OUT=$(run_fail env PION_CACHE_DIR="$W/cache3" "$PIONC" search --json --registry "$CAT_URL")
expect "$OUT" '"code":"E_REGISTRY_UNREACHABLE"' "unreachable registry without a mirror"
mv "$W/cat.git.away" "$W/cat.git"
git init -q --bare "$W/empty.git"
OUT=$(run_fail env PION_CACHE_DIR="$W/cache3" "$PIONC" search --json --registry "$W/empty.git")
expect "$OUT" '"code":"E_REGISTRY_UNREACHABLE"' "a registry without commits is unreachable, not an invalid catalog"
OUT=$(run_fail env PION_CACHE_DIR="$W/cache3" "$PIONC" search --json --offline --registry "$W/empty.git")
expect "$OUT" '"code":"E_REGISTRY_UNREACHABLE"' "an empty registry is never cached"
[ -z "$(ls -A "$W/cache3/registry" 2>/dev/null)" ] || fail "an empty registry left a mirror: $(ls -A "$W/cache3/registry")"
# A mirror a former pionc cloned while the registry was still empty (origin
# config + mirror refspec, unborn symbolic HEAD).
C8="$W/cache8"
EMPTY_KEY=$(python3 -S -c 'import hashlib, sys; print(hashlib.sha256(sys.argv[1].encode()).hexdigest())' "$W/empty.git")
mkdir -p "$C8/registry"
git clone -q --mirror "$W/empty.git" "$C8/registry/$EMPTY_KEY.git" 2>/dev/null
git --git-dir "$C8/registry/$EMPTY_KEY.git" symbolic-ref HEAD refs/heads/main
# Upstream gains a commit B on main, but its HEAD names a missing branch: B is never published.
mkdir -p "$W/src/emp"
printf '{"schema_version": 1, "packages": [{"name": "leak"}]}\n' > "$W/src/emp/catalog.json"
(cd "$W/src/emp" && $G init -q && $G add -A && $G commit -q -m B && $G push -q "$W/empty.git" main)
git --git-dir "$W/empty.git" symbolic-ref HEAD refs/heads/gone
# Neither a fresh cache nor that legacy empty mirror may leak B.
for CD in "$W/cache3" "$C8"; do
  OUT=$(run_fail env PION_CACHE_DIR="$CD" "$PIONC" search --json --refresh --registry "$W/empty.git")
  expect "$OUT" '"code":"E_REGISTRY_UNREACHABLE"' "a registry whose HEAD names no commit stays unreachable"
  OUT=$(run_fail env PION_CACHE_DIR="$CD" "$PIONC" search --json --offline --registry "$W/empty.git")
  expect "$OUT" '"code":"E_REGISTRY_UNREACHABLE"' "and is never published offline"
  case "$OUT" in *leak*) fail "the unpublished commit B leaked: $OUT" ;; esac
done
# Once upstream HEAD is valid, the empty legacy mirror is replaced by a verified fresh clone.
git --git-dir "$W/empty.git" symbolic-ref HEAD refs/heads/main
export EMPTY_B=$(git --git-dir "$W/empty.git" rev-parse refs/heads/main)
OUT=$(PION_CACHE_DIR="$C8" "$PIONC" search --json --refresh --registry "$W/empty.git")
jcheck "$OUT" 'names == ["leak"] and d["commit"] == os.environ["EMPTY_B"] and d["stale"] is False' "an unusable legacy mirror is replaced once upstream is valid"
detached_at "$C8/registry/$EMPTY_KEY.git" "$EMPTY_B" || fail "the replacement mirror is detached at B"
[ -f "$C8/registry/$EMPTY_KEY.git.replace.flock" ] && lock_free "$C8/registry/$EMPTY_KEY.git.replace.flock" || fail "the replace lock was released"

# Two processes repair the same legacy empty mirror: the slow one (held by a FIFO
# barrier right after detaching its verified clone of B, before replacing) must
# not overwrite the fast one's repair to C.
git init -q --bare "$W/empty2.git"
C10="$W/cache10"
E2_KEY=$(python3 -S -c 'import hashlib, sys; print(hashlib.sha256(sys.argv[1].encode()).hexdigest())' "$W/empty2.git")
mkdir -p "$C10/registry"
git clone -q --mirror "$W/empty2.git" "$C10/registry/$E2_KEY.git" 2>/dev/null
git --git-dir "$C10/registry/$E2_KEY.git" symbolic-ref HEAD refs/heads/main
mkdir -p "$W/src/emp2"
printf '{"schema_version": 1, "packages": [{"name": "rb"}]}\n' > "$W/src/emp2/catalog.json"
(cd "$W/src/emp2" && $G init -q && $G add -A && $G commit -q -m B && $G push -q "$W/empty2.git" main)
git --git-dir "$W/empty2.git" symbolic-ref HEAD refs/heads/main
BAR2="$W/barrier2"
mkdir -p "$BAR2/bin"
mkfifo "$BAR2/ready" "$BAR2/done"
cat > "$BAR2/bin/git" <<WRAP
#!/bin/sh
"$REAL_GIT" "\$@"
rc=\$?
case " \$* " in
  *" update-ref --no-deref HEAD "*)
    if mkdir "$BAR2/held" 2>/dev/null; then
      echo ready > "$BAR2/ready"
      read go < "$BAR2/done"
    fi ;;
esac
exit \$rc
WRAP
chmod +x "$BAR2/bin/git"
(PATH="$BAR2/bin:$PATH" PION_CACHE_DIR="$C10" "$PIONC" search --json --refresh --registry "$W/empty2.git" > "$BAR2/slow.out" 2>&1) &
SLOW2=$!
bounded sh -c 'read r < "$1"' sh "$BAR2/ready" || fail "the slow repair never detached its clone"
printf '{"schema_version": 1, "packages": [{"name": "rc"}]}\n' > "$W/src/emp2/catalog.json"
(cd "$W/src/emp2" && $G commit -q -am C && $G push -q "$W/empty2.git" main)
export REPAIR_C=$(git -C "$W/src/emp2" rev-parse HEAD)
OUT=$(PION_CACHE_DIR="$C10" "$PIONC" search --json --refresh --registry "$W/empty2.git")
jcheck "$OUT" 'names == ["rc"] and d["stale"] is False and d["commit"] == os.environ["REPAIR_C"]' "the fast repair publishes C"
echo go > "$BAR2/done"
wait "$SLOW2" || true
echo "slow repair -> $(cat "$BAR2/slow.out")"
jcheck "$(cat "$BAR2/slow.out")" 'd["ok"] and d["stale"] is True and d["commit"] == os.environ["REPAIR_C"]' "the slow repair yields to the winner C"
OUT=$(PION_CACHE_DIR="$C10" "$PIONC" search --json --offline --registry "$W/empty2.git")
jcheck "$OUT" 'names == ["rc"] and d["commit"] == os.environ["REPAIR_C"]' "the concurrent repair C survives"
detached_at "$C10/registry/$E2_KEY.git" "$REPAIR_C" || fail "HEAD stays detached at C after the slow repair"
[ -f "$C10/registry/$E2_KEY.git.replace.flock" ] && lock_free "$C10/registry/$E2_KEY.git.replace.flock" || fail "the replace lock was released"

# The process holding the replace lock is killed (-9) mid-repair, under the
# lock: the kernel drops the lock, so the next repair proceeds and publishes C.
git init -q --bare "$W/empty3.git"
C11="$W/cache11"
E3_KEY=$(python3 -S -c 'import hashlib, sys; print(hashlib.sha256(sys.argv[1].encode()).hexdigest())' "$W/empty3.git")
M11="$C11/registry/$E3_KEY.git"
mkdir -p "$C11/registry"
git clone -q --mirror "$W/empty3.git" "$M11" 2>/dev/null
git --git-dir "$M11" symbolic-ref HEAD refs/heads/main
mkdir -p "$M11.replace.lock"  # a lock directory left by an earlier pionc must not block repairs
mkdir -p "$W/src/emp3"
printf '{"schema_version": 1, "packages": [{"name": "rk"}]}\n' > "$W/src/emp3/catalog.json"
(cd "$W/src/emp3" && $G init -q && $G add -A && $G commit -q -m C && $G push -q "$W/empty3.git" main)
git --git-dir "$W/empty3.git" symbolic-ref HEAD refs/heads/main
export KILL_C=$(git -C "$W/src/emp3" rev-parse HEAD)
BAR3="$W/barrier3"
mkdir -p "$BAR3/bin"
mkfifo "$BAR3/ready" "$BAR3/done"
cat > "$BAR3/bin/git" <<WRAP
#!/bin/sh
"$REAL_GIT" "\$@"
rc=\$?
case " \$* " in
  *" --git-dir $M11 rev-parse "*)
    # 1st: the up-front usability check; 2nd: the re-check under the lock.
    if ! mkdir "$BAR3/first" 2>/dev/null && mkdir "$BAR3/held" 2>/dev/null; then
      echo ready > "$BAR3/ready"
      read go < "$BAR3/done"
    fi ;;
esac
exit \$rc
WRAP
chmod +x "$BAR3/bin/git"
PATH="$BAR3/bin:$PATH" PION_CACHE_DIR="$C11" "$PIONC" search --json --refresh --registry "$W/empty3.git" > "$BAR3/holder.out" 2>&1 &
HOLDER=$!
bounded sh -c 'read r < "$1"' sh "$BAR3/ready" || fail "the repair never reached its re-check under the lock"
lock_free "$M11.replace.flock" && fail "fixture: the repair must hold the lock while paused"
kill -9 "$HOLDER"
wait "$HOLDER" 2>/dev/null || true
# Its git child is still blocked in the barrier: the lock fd is close-on-exec,
# so the kernel has already released the lock.
lock_free "$M11.replace.flock" || fail "the kernel released the lock of the killed holder"
echo go > "$BAR3/done"
OUT=$(PION_CACHE_DIR="$C11" "$PIONC" search --json --refresh --registry "$W/empty3.git")
jcheck "$OUT" 'names == ["rk"] and d["stale"] is False and d["commit"] == os.environ["KILL_C"]' "after the lock holder is killed, the next repair succeeds"
OUT=$(PION_CACHE_DIR="$C11" "$PIONC" search --json --offline --registry "$W/empty3.git")
jcheck "$OUT" 'names == ["rk"] and d["commit"] == os.environ["KILL_C"]' "the repaired mirror is readable offline"
detached_at "$M11" "$KILL_C" || fail "the repaired mirror is detached at C"
# PION_REGISTRY="" means unset: the default registry, here a pre-seeded mirror read offline.
C6="$W/cache6"
DEF_KEY=$(python3 -S -c 'import hashlib; print(hashlib.sha256(b"https://github.com/AFK-surf/pion-packages.git").hexdigest())')
mkdir -p "$C6/registry"
git clone -q --mirror "$W/cat.git" "$C6/registry/$DEF_KEY.git"
OUT=$(cd "$W/src" && PION_CACHE_DIR="$C6" PION_REGISTRY= "$PIONC" search --json --offline json5)
jcheck "$OUT" 'd["source"] == "default" and d["registry"] == "https://github.com/AFK-surf/pion-packages.git" and names == ["json5"]' "PION_REGISTRY=\"\" falls through to the default registry"

# --- source priority, relative paths and the shared mirror cache key ----------
C4="$W/cache4"
mkdir -p "$W/proj/sub"
printf '[package]\nname = "proj"\nversion = "0.1.0"\n\n[registry]\nurl = "../cat.git"\n' > "$W/proj/pion.toml"
R1=$(cd "$W/proj" && PION_CACHE_DIR="$C4" "$PIONC" search --json json)
jcheck "$R1" 'd["source"] == "manifest" and d["registry"].startswith("/") and d["registry"].endswith("/cat.git") and "/../" not in d["registry"]' "[registry] url relative to pion.toml beats PION_REGISTRY=off"
R2=$(cd "$W/proj/sub" && PION_CACHE_DIR="$C4" "$PIONC" search --json --registry ../../cat.git json)
jcheck "$R2" 'd["source"] == "flag"' "--registry relative to PWD"
[ "$(printf '%s' "$R1" | python3 -c 'import json,sys; print(json.load(sys.stdin)["registry"])')" = "$(printf '%s' "$R2" | python3 -c 'import json,sys; print(json.load(sys.stdin)["registry"])')" ] || fail "manifest-relative and PWD-relative paths normalize to the same registry"
[ "$(ls -d "$C4"/registry/*.git | wc -l | tr -d ' ')" = 1 ] || fail "both share one mirror: $(ls "$C4/registry")"
mkdir -p "$W/broken"
printf '[package]\nname = "broken"\n\n[registry]\nurl = "unterminated\n' > "$W/broken/pion.toml"
OUT=$(cd "$W/broken" && run_fail "$PIONC" search --json)
expect "$OUT" '"code":"E_INVALID_MANIFEST"' "a broken pion.toml is an error, not skipped"
OUT=$(cd "$W/broken" && run_fail "$PIONC" search --json --registry "$CAT_URL")
expect "$OUT" '"code":"E_INVALID_MANIFEST"' "a broken pion.toml is an error even with --registry"

# --- UTF-8 paths: --registry, [registry] url and PION_REGISTRY share one mirror
mkdir -p "$W/中文" "$W/项目"
git clone -q --bare "$W/src/cat" "$W/中文/包索引.git"
printf '[package]\nname = "proj"\nversion = "0.1.0"\n\n[registry]\nurl = "../中文/包索引.git"\n' > "$W/项目/pion.toml"
C5="$W/cache5"
U1=$(cd "$W/项目" && PION_CACHE_DIR="$C5" "$PIONC" search --json json5)
U2=$(cd "$W/中文" && PION_CACHE_DIR="$C5" "$PIONC" search --json --registry 包索引.git json5)
U3=$(cd "$W" && PION_CACHE_DIR="$C5" PION_REGISTRY=中文/包索引.git "$PIONC" search --json json5)
echo "search (UTF-8 path) -> $U1"
for U in "$U1" "$U2" "$U3"; do
  jcheck "$U" 'd["registry"].endswith("/中文/包索引.git") and d["registry"].startswith("/") and names == ["json5"]' "a UTF-8 registry path survives normalization byte for byte"
done
jcheck "$U1" 'd["source"] == "manifest"' "UTF-8 [registry] url"
jcheck "$U2" 'd["source"] == "flag"' "UTF-8 --registry"
jcheck "$U3" 'd["source"] == "env"' "UTF-8 PION_REGISTRY"
[ "$(printf '%s\n%s\n%s\n' "$U1" "$U2" "$U3" | python3 -c 'import json,sys; print(len({json.loads(l)["registry"] for l in sys.stdin}))')" = 1 ] || fail "the three UTF-8 sources normalize to one registry"
[ "$(ls -d "$C5"/registry/*.git | wc -l | tr -d ' ')" = 1 ] || fail "the three UTF-8 sources share one mirror: $(ls "$C5/registry")"
"$PIONC" init --json "$W/app5" > /dev/null
OUT=$(cd "$W" && "$PIONC" add --json mylib --registry 中文/包索引.git "$W/app5")
jcheck "$OUT" 'd["ok"] and d["location"].endswith("/中文/包索引.git")' "add --json keeps a UTF-8 location intact"
grep -q 'registry = "/.*/中文/包索引.git" }' "$W/app5/pion.toml" || fail "pion.toml keeps the UTF-8 registry path: $(cat "$W/app5/pion.toml")"
OUT=$("$PIONC" update --json mylib "$W/app5")
expect "$OUT" '"ok":true' "update re-reads the UTF-8 registry path from pion.toml"

# --- legacy index/ registry (no catalog.json) ---------------------------------
mkdir -p "$W/src/legacy/index/nested"
printf 'name = "alpha"\nversion = "1.2.0"\ngit = "%s"\ntag = "v1"\n\n\n' "$LIB_URL" > "$W/src/legacy/index/alpha.toml"
printf 'version = "0.3.0"\ngit = "%s"\nbranch = "main"\nsubdir = "pkgs/beta"\n' "$LIB_URL" > "$W/src/legacy/index/beta.toml"
printf 'version = "9.9.9"\ngit = "x"\n' > "$W/src/legacy/index/9bad.toml"
printf 'version = "9.9.9"\ngit = "x"\n' > "$W/src/legacy/index/nested/gamma.toml"
: > "$W/src/legacy/index/.gitkeep"
(cd "$W/src/legacy" && $G init -q && $G add -A && $G commit -q -m legacy)
git clone -q --bare "$W/src/legacy" "$W/legacy.git"
CATF=
OUT=$("$PIONC" search --json --registry "$W/legacy.git")
echo "search (index) -> $OUT"
jcheck "$OUT" 'd["format"] == "index" and names == ["alpha", "beta"]' "index/ fallback lists regular, validly named .toml entries only"
jcheck "$OUT" 'd["packages"][0]["version"] == "1.2.0" and d["packages"][0]["tag"] == "v1" and d["packages"][1]["subdir"] == "pkgs/beta" and d["packages"][1]["category"] == "" and d["packages"][1]["keywords"] == [] and d["packages"][1]["wasm32"] is None' "index entries fill defaults"
OUT=$("$PIONC" search --json --registry "$W/legacy.git" --category core alpha)
jcheck "$OUT" 'd["count"] == 0' "an empty category never matches --category"

# --- invalid catalogs never fall back to index/ -------------------------------
for CASE in broken schema2 nullsum nullwasm badname; do
  mkdir -p "$W/src/$CASE/index"
  printf 'version = "1.0.0"\ngit = "x"\n' > "$W/src/$CASE/index/fallback.toml"
  case "$CASE" in
    broken) printf '{"schema_version": 1, "packages": [' ;;
    schema2) printf '{"schema_version": 2, "packages": []}\n' ;;
    nullsum) printf '{"schema_version": 1, "packages": [{"name": "a", "summary": null}]}\n' ;;
    nullwasm) printf '{"schema_version": 1, "packages": [{"name": "a", "wasm32": null}]}\n' ;;
    badname) printf '{"schema_version": 1, "packages": [{"name": "bad name"}]}\n' ;;
  esac > "$W/src/$CASE/catalog.json"
  (cd "$W/src/$CASE" && $G init -q && $G add -A && $G commit -q -m "$CASE")
  git clone -q --bare "$W/src/$CASE" "$W/$CASE.git"
  OUT=$(run_fail "$PIONC" search --json --registry "$W/$CASE.git")
  echo "search ($CASE catalog) -> $OUT"
  expect "$OUT" '"code":"E_REGISTRY_INVALID_CATALOG"' "$CASE catalog.json is reported"
  expect "$OUT" '"ok":false' "$CASE catalog.json fails"
  case "$CASE" in
    schema2) expect "$OUT" 'unsupported schema_version 2' "schema_version message" ;;
    nullsum) expect "$OUT" '`summary` must be a string' "explicit null summary" ;;
    nullwasm) expect "$OUT" '`wasm32` must be a boolean' "explicit null wasm32" ;;
    badname) expect "$OUT" 'invalid package name' "invalid catalog package name" ;;
  esac
done
) > "$W/group2.log" 2>&1 &
GROUP_PIDS="$GROUP_PIDS $!"

(
export PION_CACHE_DIR="$W/cache_g3"
# The next two scenarios hold for both kinds of mirror: a registry given as a path
# is mirrored whole, one given as a URL thin (its newest commit, of it the index).
for KIND in whole thin; do
(
W="$W/$KIND"
mkdir -p "$W/src"
if [ "$KIND" = thin ]; then R="file://$W"; else R="$W"; fi
# --- the upstream default branch moves ----------------------------------------
mkdir -p "$W/src/br"
printf '{"schema_version": 1, "packages": [{"name": "first"}]}\n' > "$W/src/br/catalog.json"
(cd "$W/src/br" && $G init -q && $G add -A && $G commit -q -m first)
git clone -q --bare "$W/src/br" "$W/br.git"
C7="$W/cache7"
OUT=$(PION_CACHE_DIR="$C7" "$PIONC" search --json --registry "$R/br.git")
jcheck "$OUT" 'names == ["first"] and d["packages"][0]["wasm32"] is None and d["packages"][0]["world_free"] is None and d["packages"][0]["summary"] == ""' "default branch main; omitted catalog fields take their defaults (null flags)"
detached_at "$(ls -d "$C7"/registry/*.git)" "$(git -C "$W/src/br" rev-parse HEAD)" || fail "a fresh mirror is born with a detached HEAD at the upstream commit"
printf '{"schema_version": 1, "packages": [{"name": "second"}]}\n' > "$W/src/br/catalog.json"
(cd "$W/src/br" && $G checkout -q -b trunk && $G commit -q -am second && $G push -q "$W/br.git" trunk)
export TRUNK=$(git -C "$W/src/br" rev-parse HEAD)
git --git-dir "$W/br.git" symbolic-ref HEAD refs/heads/trunk
git --git-dir "$W/br.git" branch -q -D main
OUT=$(PION_CACHE_DIR="$C7" "$PIONC" search --json --refresh --registry "$R/br.git")
jcheck "$OUT" 'names == ["second"] and d["stale"] is False and d["commit"] == os.environ["TRUNK"]' "--refresh follows a new upstream default branch (old one deleted)"
STAMP1=$(cat "$C7"/registry/*.git/.pion_last_fetch)
# Upstream deletes the published branch and points HEAD at a branch that does not exist.
git --git-dir "$W/br.git" symbolic-ref HEAD refs/heads/gone
git --git-dir "$W/br.git" update-ref -d refs/heads/trunk
OUT=$(PION_CACHE_DIR="$C7" "$PIONC" search --json --refresh --registry "$R/br.git")
jcheck "$OUT" 'names == ["second"] and d["stale"] is True and d["commit"] == os.environ["TRUNK"]' "deleted branch + dangling upstream HEAD: the refresh fails as stale and the last snapshot stays readable"
[ "$STAMP1" = "$(cat "$C7"/registry/*.git/.pion_last_fetch)" ] || fail "a failed refresh renewed the TTL stamp"
OUT=$(PION_CACHE_DIR="$C7" "$PIONC" search --json --offline --registry "$R/br.git")
jcheck "$OUT" 'names == ["second"] and d["commit"] == os.environ["TRUNK"]' "after the failed mid-refresh the old mirror HEAD is intact and readable"
# Upstream HEAD detached at a commit no branch or tag points to: --refresh must fetch it explicitly.
printf '{"schema_version": 1, "packages": [{"name": "third"}]}\n' > "$W/src/br/catalog.json"
(cd "$W/src/br" && $G commit -q -am third && $G push -q "$W/br.git" HEAD:refs/tmp/third)
export DETACHED=$(git -C "$W/src/br" rev-parse HEAD)
git --git-dir "$W/br.git" update-ref --no-deref HEAD "$DETACHED"
git --git-dir "$W/br.git" update-ref -d refs/tmp/third
[ -z "$(git --git-dir "$W/br.git" for-each-ref --points-at "$DETACHED")" ] || fail "fixture: the detached commit must be unreferenced"
OUT=$(PION_CACHE_DIR="$C7" "$PIONC" search --json --refresh --registry "$R/br.git")
jcheck "$OUT" 'names == ["third"] and d["stale"] is False and d["commit"] == os.environ["DETACHED"]' "--refresh follows a detached upstream HEAD outside every ref"
M7=$(ls -d "$C7"/registry/*.git)
detached_at "$M7" "$DETACHED" || fail "a successful refresh publishes a detached HEAD at the new commit"
# Upstream: trunk = A (= the published commit) and HEAD -> trunk; a refresh keeps HEAD detached at A.
git --git-dir "$W/br.git" update-ref refs/heads/trunk "$DETACHED"
git --git-dir "$W/br.git" symbolic-ref HEAD refs/heads/trunk
export TRUNK_A="$DETACHED"
OUT=$(PION_CACHE_DIR="$C7" "$PIONC" search --json --refresh --registry "$R/br.git")
jcheck "$OUT" 'names == ["third"] and d["stale"] is False and d["commit"] == os.environ["TRUNK_A"]' "refresh to trunk A"
detached_at "$M7" "$TRUNK_A" || fail "HEAD stays detached even when upstream HEAD is a branch"
# An older pionc left a symbolic HEAD -> refs/heads/trunk (in a whole mirror; it made
# no other). Upstream force-pushes B to trunk (the fetch pulls it) and breaks its HEAD:
# the snapshot must stay A, never B.
[ "$KIND" = thin ] || git --git-dir "$M7" symbolic-ref HEAD refs/heads/trunk
STAMP2=$(cat "$M7/.pion_last_fetch")
printf '{"schema_version": 1, "packages": [{"name": "fourth"}]}\n' > "$W/src/br/catalog.json"
(cd "$W/src/br" && $G commit -q -am fourth && $G push -q -f "$W/br.git" HEAD:refs/heads/trunk)
export TRUNK_B=$(git -C "$W/src/br" rev-parse HEAD)
git --git-dir "$W/br.git" symbolic-ref HEAD refs/heads/gone
OUT=$(PION_CACHE_DIR="$C7" "$PIONC" search --json --refresh --registry "$R/br.git")
jcheck "$OUT" 'names == ["third"] and d["stale"] is True and d["commit"] == os.environ["TRUNK_A"]' "a fetched-but-unpublished commit never replaces the snapshot (symbolic HEAD migrated first)"
OUT=$(PION_CACHE_DIR="$C7" "$PIONC" search --json --offline --registry "$R/br.git")
jcheck "$OUT" 'names == ["third"] and d["commit"] == os.environ["TRUNK_A"]' "offline still reads the published snapshot"
[ "$STAMP2" = "$(cat "$M7/.pion_last_fetch")" ] || fail "a failed refresh renewed the TTL stamp"
detached_at "$M7" "$TRUNK_A" || fail "the legacy symbolic HEAD was detached at A"
[ "$KIND" = thin ] || [ "$(git --git-dir "$M7" rev-parse refs/heads/trunk)" = "$TRUNK_B" ] || fail "fixture: the fetch must have moved trunk to B"

# --- a slow refresh never overwrites a newer concurrent publish ---------------
# Mirror at A, upstream at B. Refresh #1 is held (FIFO barrier in a `git`
# wrapper, no sleeps) right after its ls-remote saw B; meanwhile upstream moves
# to C and refresh #2 publishes C; then #1 resumes and its CAS publish of B fails.
mkdir -p "$W/src/cc"
printf '{"schema_version": 1, "packages": [{"name": "ca"}]}\n' > "$W/src/cc/catalog.json"
(cd "$W/src/cc" && $G init -q && $G add -A && $G commit -q -m A)
git clone -q --bare "$W/src/cc" "$W/cc.git"
C9="$W/cache9"
PION_CACHE_DIR="$C9" "$PIONC" search --json --registry "$R/cc.git" > /dev/null
M9=$(ls -d "$C9"/registry/*.git)
printf '{"schema_version": 1, "packages": [{"name": "cb"}]}\n' > "$W/src/cc/catalog.json"
(cd "$W/src/cc" && $G commit -q -am B && $G push -q "$W/cc.git" main)
BAR="$W/barrier"
mkdir -p "$BAR/bin"
mkfifo "$BAR/ready" "$BAR/done"
cat > "$BAR/bin/git" <<WRAP
#!/bin/sh
"$REAL_GIT" "\$@"
rc=\$?
case " \$* " in
  *" ls-remote "*)
    if mkdir "$BAR/held" 2>/dev/null; then
      echo ready > "$BAR/ready"
      read go < "$BAR/done"
    fi ;;
esac
exit \$rc
WRAP
chmod +x "$BAR/bin/git"
(PATH="$BAR/bin:$PATH" PION_CACHE_DIR="$C9" "$PIONC" search --json --refresh --registry "$R/cc.git" > "$BAR/slow.out" 2>&1; echo "$?" > "$BAR/slow.rc") &
SLOW=$!
bounded sh -c 'read r < "$1"' sh "$BAR/ready" || fail "the slow refresh never reached its ls-remote"
printf '{"schema_version": 1, "packages": [{"name": "cc"}]}\n' > "$W/src/cc/catalog.json"
(cd "$W/src/cc" && $G commit -q -am C && $G push -q "$W/cc.git" main)
export COMMIT_C=$(git -C "$W/src/cc" rev-parse HEAD)
OUT=$(PION_CACHE_DIR="$C9" "$PIONC" search --json --refresh --registry "$R/cc.git")
jcheck "$OUT" 'names == ["cc"] and d["stale"] is False and d["commit"] == os.environ["COMMIT_C"]' "the fast refresh publishes C"
echo go > "$BAR/done"
wait "$SLOW" || true
echo "slow refresh -> $(cat "$BAR/slow.out")"
jcheck "$(cat "$BAR/slow.out")" 'd["ok"] and d["stale"] is True and d["commit"] == os.environ["COMMIT_C"]' "the slow refresh loses the CAS and reads the winner C"
OUT=$(PION_CACHE_DIR="$C9" "$PIONC" search --json --offline --registry "$R/cc.git")
jcheck "$OUT" 'names == ["cc"] and d["commit"] == os.environ["COMMIT_C"]' "the newer publish C survives the slow refresh"
detached_at "$M9" "$COMMIT_C" || fail "HEAD stays detached at C"
case "$KIND $M7 $M9" in
  whole*.thin.git*) fail "a path is mirrored whole: $M7 $M9" ;;
  "thin "*.thin.git" "*.thin.git | whole*) ;;
  *) fail "a URL is mirrored thin: $M7 $M9" ;;
esac
) || exit 1
done

# --- a thin mirror: one commit, and of its files only the index ----------------
mkdir -p "$W/src/thin/index" "$W/src/thin/packages/tlib/src"
printf '[package]\nname = "tlib"\nversion = "1.0.0"\n' > "$W/src/thin/packages/tlib/pion.toml"
printf 'pub fn answer() -> Int { 1 }\n' > "$W/src/thin/packages/tlib/src/lib.pion"
TURL="file://$W/thin.git"
for V in 1 2 3; do
  printf 'name = "tlib"\nversion = "%s.0.0"\ngit = "%s"\nbranch = "main"\nsubdir = "packages/tlib"\n' "$V" "$TURL" > "$W/src/thin/index/tlib.toml"
  printf 'name = "other"\nversion = "0.1.0"\ngit = "%s"\nbranch = "main"\n' "$TURL" > "$W/src/thin/index/other.toml"
  (cd "$W/src/thin" && { [ -d .git ] || $G init -q; } && $G add -A && $G commit -q -m "v$V")
done
git clone -q --bare "$W/src/thin" "$W/thin.git"
git --git-dir "$W/thin.git" config uploadpack.allowFilter true
TKEY=$(python3 -S -c 'import hashlib, sys; print(hashlib.sha256(sys.argv[1].encode()).hexdigest())' "$TURL")
C12="$W/cache12"
M12="$C12/registry/$TKEY.thin.git"
# A git that writes down what goes over the network, and with GIT_OLD=1 is too old for `--filter`.
export TLOG="$W/thin.log"
mkdir -p "$W/tbin"
cat > "$W/tbin/git" <<WRAP
#!/bin/sh
for a in "\$@"; do
  case \$a in
    clone | fetch | ls-remote) echo "\$*" >> "$TLOG" ;;
    --filter=*) if [ -n "\${GIT_OLD:-}" ]; then echo "error: unknown option \\\`filter=blob:none'" >&2; exit 129; fi ;;
  esac
done
exec "$REAL_GIT" "\$@"
WRAP
chmod +x "$W/tbin/git"
tsearch() { : > "$TLOG"; PATH="$W/tbin:$PATH" PION_CACHE_DIR="$C12" PION_GIT_RETRY_BACKOFF_MS=0 "$PIONC" search --json --registry "$TURL" "$@"; }
sent() { grep -c -- "$1" "$TLOG" || true; } # sent <text>: how many of those commands have it
lacks() { git --git-dir "$M12" rev-list --objects --missing=print --max-count=1 HEAD -- "$@" | grep -c '^?' || true; }
OUT=$(tsearch)
jcheck "$OUT" 'names == ["other", "tlib"] and d["packages"][1]["version"] == "3.0.0" and d["stale"] is False' "a thin mirror lists the packages"
[ ! -e "$C12/registry/$TKEY.git" ] || fail "a URL needs no whole mirror"
detached_at "$M12" "$(git -C "$W/src/thin" rev-parse HEAD)" || fail "a thin mirror is born with a detached HEAD at the upstream commit"
[ "$(git --git-dir "$M12" rev-list --count HEAD)" = 1 ] || fail "a thin mirror holds one commit, not upstream's three"
[ "$(lacks packages)" = 2 ] || fail "a package's sources stay on the server: $(lacks packages)"
[ "$(lacks index)" = 0 ] || fail "the index is all there"
[ "$(sent ' clone ') $(sent ' fetch ')" = "1 1" ] || fail "one clone, one fetch for the files: $(cat "$TLOG")"
OUT=$(tsearch --refresh)
jcheck "$OUT" 'd["stale"] is False' "a refresh with nothing new"
[ "$(sent ls-remote) $(sent ' fetch ')" = "1 0" ] || fail "with nothing new a refresh only asks: $(cat "$TLOG")"
# One entry changes: the commit and that file are fetched, over the lock that a killed git left.
sed 's/3\.0\.0/4.0.0/' "$W/src/thin/index/tlib.toml" > "$W/tlib4.toml"
cp "$W/tlib4.toml" "$W/src/thin/index/tlib.toml"
(cd "$W/src/thin" && $G commit -q -am v4 && $G push -q "$W/thin.git" main)
: > "$M12/shallow.lock"
OUT=$(tsearch --refresh)
jcheck "$OUT" 'd["packages"][1]["version"] == "4.0.0" and d["stale"] is False' "a refresh brings the new commit"
[ "$(sent --depth=1) $(sent ' fetch ')" = "1 2" ] || fail "one fetch for the commit, one for the file: $(cat "$TLOG")"
[ "$(sent "$(git -C "$W/src/thin" rev-parse HEAD:index/tlib.toml)") $(sent "$(git -C "$W/src/thin" rev-parse HEAD:index/other.toml)")" = "1 0" ] || fail "only the file that changed is fetched: $(cat "$TLOG")"
[ "$(git --git-dir "$M12" rev-list --count HEAD) $(lacks packages) $(lacks index)" = "1 2 0" ] || fail "the refreshed mirror is as thin as before"
# A file of the index is lost: the next refresh brings it back, though upstream did not move.
rm -rf "$W/c12.lost" && cp -R "$C12" "$W/c12.lost"
(
C12="$W/c12.lost"
M12="$C12/registry/$TKEY.thin.git"
find "$M12/objects/pack" -type f | while read -r F; do chmod u+w "$F"; done
for F in "$M12"/objects/pack/*.pack; do
  [ "$(git --git-dir "$M12" show-index < "${F%.pack}.idx" | wc -l | tr -d ' ')" -gt 2 ] || rm -f "${F%.pack}".*
done
[ "$(git --git-dir "$M12" rev-list --count HEAD) $(lacks index)" = "1 2" ] || fail "fixture: the files of the index must be lost, and only they"
OUT=$(tsearch --refresh)
jcheck "$OUT" 'd["packages"][1]["version"] == "4.0.0" and d["stale"] is False' "a lost file is fetched again"
[ "$(lacks index)" = 0 ] || fail "the index is whole again"
) || exit 1
# Two refreshes at once: the second waits while the first fetches, and finds the commit there.
sed 's/4\.0\.0/5.0.0/' "$W/tlib4.toml" > "$W/src/thin/index/tlib.toml"
(cd "$W/src/thin" && $G commit -q -am v5 && $G push -q "$W/thin.git" main)
TBAR="$W/tbar"
mkdir -p "$TBAR/bin"
mkfifo "$TBAR/ready" "$TBAR/asked" "$TBAR/go"
cat > "$TBAR/bin/git" <<WRAP
#!/bin/sh
case " \$* " in
  *" fetch "*" --depth=1 "*)
    echo depth >> "$TBAR/log"
    if mkdir "$TBAR/held" 2>/dev/null; then echo ready > "$TBAR/ready"; read _ < "$TBAR/go"; fi ;;
  *" ls-remote "*)
    "$REAL_GIT" "\$@"; rc=\$?
    if [ -d "$TBAR/held" ]; then echo asked > "$TBAR/asked"; fi
    exit \$rc ;;
esac
exec "$REAL_GIT" "\$@"
WRAP
chmod +x "$TBAR/bin/git"
trefresh() { PATH="$TBAR/bin:$PATH" PION_CACHE_DIR="$C12" "$PIONC" search --json --refresh --registry "$TURL"; }
trefresh > "$TBAR/1.out" &
T1=$!
bounded sh -c 'read r < "$1"' sh "$TBAR/ready" || fail "the first refresh never fetched"
trefresh > "$TBAR/2.out" &
T2=$!
bounded sh -c 'read r < "$1"' sh "$TBAR/asked" || fail "the second refresh never asked"
echo go > "$TBAR/go"
wait "$T1" && wait "$T2" || fail "two refreshes at once: $(cat "$TBAR/1.out" "$TBAR/2.out")"
for N in 1 2; do
  jcheck "$(cat "$TBAR/$N.out")" 'd["packages"][1]["version"] == "5.0.0"' "refresh $N of two at once"
done
[ "$(wc -l < "$TBAR/log" | tr -d ' ')" = 1 ] || fail "two refreshes at once fetch the commit once"
# `add` reads its entry from the thin mirror, and the package comes from its own repository.
"$PIONC" init --json "$W/tapp" > /dev/null
OUT=$(PION_CACHE_DIR="$C12" "$PIONC" add --json --registry "$TURL" tlib "$W/tapp")
expect "$OUT" '"ok":true' "add from a thin mirror"
[ "$(lacks packages)" = 2 ] || fail "add fetched a package's sources into the mirror"
# git tidies the mirror up by itself, and what is published stays whole.
git --git-dir "$M12" config gc.autoPackLimit 1
for V in 1 2 3; do
  sed "s/4\.0\.0/6.$V.0/" "$W/tlib4.toml" > "$W/src/thin/index/tlib.toml"
  (cd "$W/src/thin" && $G commit -q -am "v6.$V" && $G push -q "$W/thin.git" main)
  OUT=$(tsearch --refresh)
  jcheck "$OUT" 'd["packages"][1]["version"] == "6.'"$V"'.0" and d["stale"] is False' "refresh $V with a gc"
  [ "$(git --git-dir "$M12" rev-list --count HEAD) $(lacks packages) $(lacks index)" = "1 2 0" ] || fail "refresh $V with a gc left the mirror as it should be"
done
[ "$(ls "$M12"/objects/pack/*.pack | wc -l | tr -d ' ')" -le 3 ] || fail "gc did not run: $(ls "$M12/objects/pack")"
# A server that sends no part of a commit sends the whole commit: that serves as well.
git --git-dir "$W/thin.git" config uploadpack.allowFilter false
C12="$W/cache12b"
M12="$C12/registry/$TKEY.thin.git"
OUT=$(tsearch)
jcheck "$OUT" 'names == ["other", "tlib"] and d["stale"] is False' "a server without filters"
[ "$(git --git-dir "$M12" rev-list --count HEAD) $(lacks packages) $(sent ' fetch ')" = "1 0 0" ] || fail "a server without filters sends one whole commit, and nothing is left to fetch: $(cat "$TLOG")"
# A git (or a server) that cannot do this gets the whole mirror, which then stays the one in use.
C12="$W/cache12c"
OUT=$(GIT_OLD=1 tsearch)
jcheck "$OUT" 'names == ["other", "tlib"] and d["stale"] is False' "a git without filters"
[ "$(sent --filter) $(sent --mirror)" = "1 1" ] || fail "the whole mirror comes after the thin one failed: $(cat "$TLOG")"
[ "$(ls -d "$C12"/registry/*.git)" = "$C12/registry/$TKEY.git" ] || fail "only the whole mirror is left: $(ls "$C12/registry")"
OUT=$(tsearch --refresh)
jcheck "$OUT" 'd["stale"] is False' "the whole mirror is refreshed"
[ "$(sent --filter) $(sent --prune)" = "0 1" ] || fail "a mirror that is there whole stays whole: $(cat "$TLOG")"
# No server: the reason comes at once, without a second try for the whole mirror.
C12="$W/cache12d"
: > "$TLOG"
OUT=$(PATH="$W/tbin:$PATH" PION_CACHE_DIR="$C12" PION_GIT_RETRY_BACKOFF_MS=0 run_fail "$PIONC" search --json --registry "file://$W/absent.git")
expect "$OUT" '"code":"E_REGISTRY_UNREACHABLE"' "a registry that is not there"
[ "$(sent ' clone ')" = 1 ] || fail "a registry that is not there is asked for once: $(cat "$TLOG")"

# --- Windows drive roots are local paths, `g:repo.git` is an scp remote -------
OUT=$(run_fail "$PIONC" search --json --offline --registry C:)
expect "$OUT" '"code":"E_REGISTRY_UNREACHABLE"' "--registry C: offline"
expect "$OUT" 'registry C:/ has no usable cached mirror' "--registry C: normalizes to the drive root C:/"
mkdir -p "$W/drivep"
printf '[package]\nname = "drivep"\nversion = "0.1.0"\n\n[registry]\nurl = "C:"\n' > "$W/drivep/pion.toml"
OUT=$(cd "$W/drivep" && run_fail "$PIONC" search --json --offline)
expect "$OUT" 'registry C:/ has no usable cached mirror' "[registry] url = \"C:\" is the drive root, not <manifest_dir>/C:"
OUT=$(run_fail "$PIONC" search --json --offline --registry g:repo.git)
expect "$OUT" 'registry g:repo.git has no usable cached mirror' "g:repo.git stays an scp-style remote"

# --- concurrent cold-cache git dep fetch serializes on <repo>.flock -----------
mkdir -p "$W/src/flocklib/src" "$W/flockapp/src"
printf '[package]\nname = "flocklib"\nversion = "0.1.0"\n' > "$W/src/flocklib/pion.toml"
printf 'pub fn answer() -> Int { 42 }\n' > "$W/src/flocklib/src/lib.pion"
(cd "$W/src/flocklib" && $G init -q && $G add -A && $G commit -q -m init)
git clone -q --bare "$W/src/flocklib" "$W/flocklib.git"
FLOCK_REV=$(git --git-dir "$W/flocklib.git" rev-parse HEAD)
cat > "$W/flockapp/pion.toml" <<TOML
[package]
name = "flockapp"
version = "0.1.0"

[dependencies]
flocklib = { git = "$W/flocklib.git", branch = "main" }
TOML
cat > "$W/flockapp/src/main.pion" <<'PION'
import "flocklib"
pub fn main(world : World) -> Int {
  io_println(world, flocklib::answer().to_string())
  0
}
PION
# Seed pion.lock once in a throwaway cache, then test 5 concurrent cold fetches.
PION_CACHE_DIR="$W/cache_flock_seed" "$PIONC" fetch --json "$W/flockapp" > /dev/null
grep -q "$FLOCK_REV" "$W/flockapp/pion.lock" || fail "flockapp pion.lock missing $FLOCK_REV"
FBAR="$W/flock_bar"
mkdir -p "$FBAR/bin" "$FBAR/logs"
mkfifo "$FBAR/ready" "$FBAR/go"
cat > "$FBAR/bin/git" <<WRAP
#!/bin/sh
case " \$* " in
  *" init "*" --bare "*)
    echo init >> "$FBAR/counts.log"
    if mkdir "$FBAR/held" 2>/dev/null; then
      echo ready > "$FBAR/ready"
      read _ < "$FBAR/go"
    fi ;;
  *" fetch "*)
    echo fetch >> "$FBAR/counts.log" ;;
  *" checkout "*)
    echo checkout >> "$FBAR/counts.log" ;;
esac
exec "$REAL_GIT" "\$@"
WRAP
chmod +x "$FBAR/bin/git"
C_FLOCK="$W/cache_flock_cold"
FPIDS=""
for k in 1 2 3 4 5; do
  (PATH="$FBAR/bin:$PATH" PION_CACHE_DIR="$C_FLOCK" "$PIONC" fetch --locked --json "$W/flockapp" > "$FBAR/logs/p$k.out" 2>&1; echo "$?" > "$FBAR/logs/p$k.rc") &
  FPIDS="$FPIDS $!"
done
bounded sh -c 'read r < "$1"' sh "$FBAR/ready" || fail "first concurrent fetch never entered git init --bare"
echo go > "$FBAR/go"
for fp in $FPIDS; do
  wait "$fp" || true
done
for k in 1 2 3 4 5; do
  rc=$(cat "$FBAR/logs/p$k.rc" 2>/dev/null || echo 1)
  [ "$rc" = 0 ] || fail "concurrent cold fetch #$k failed (rc=$rc): $(cat "$FBAR/logs/p$k.out")"
done
N_INIT=$(grep -c '^init$' "$FBAR/counts.log" || true)
N_FETCH=$(grep -c '^fetch$' "$FBAR/counts.log" || true)
N_CO=$(grep -c '^checkout$' "$FBAR/counts.log" || true)
echo "concurrent 5x cold fetch counts: init=$N_INIT fetch=$N_FETCH checkout=$N_CO"
[ "$N_INIT" = 1 ] || fail "expected exactly 1 git init --bare under <repo>.flock, got $N_INIT"
[ "$N_FETCH" = 1 ] || fail "expected exactly 1 git fetch under <repo>.flock, got $N_FETCH"
[ "$N_CO" = 1 ] || fail "expected exactly 1 git checkout under <repo>.flock + <rev>.flock, got $N_CO"
[ -f "$C_FLOCK/git/repos-v2/"*.git.flock ] || fail "expected <repo>.flock file in git cache"
[ -f "$C_FLOCK/git/checkouts/$FLOCK_REV.flock" ] || fail "expected checkouts/<rev>.flock file in git cache"
[ -f "$C_FLOCK/git/checkouts/$FLOCK_REV.ro" ] || fail "expected checkouts/<rev>.ro seal file in git cache"

# --- extract-lean --pkg <member> [--locked] [--offline] loads only closure ----
mkdir -p "$W/exws/pure_core/src" "$W/exws/heavy_ui/src"
cat > "$W/exws/pion.toml" <<TOML
[workspace]
members = ["pure_core", "heavy_ui"]

[workspace.dependencies]
ws_missing_invar = { git = "$W/does_not_exist_ws_960mb.git", branch = "main" }
TOML
cat > "$W/exws/pion.lock" <<TOML
# pion.lock - auto-generated by pionc; commit to version control
[[package]]
name = "missing_big_dep"
git = "$W/does_not_exist_960mb.git"
ref = "branch:main"
rev = "0123456789abcdef0123456789abcdef01234567"
TOML
cp "$W/exws/pion.lock" "$W/exws_lock.orig"
cat > "$W/exws/pure_core/pion.toml" <<'TOML'
[package]
name = "pure_core"
version = "0.1.0"
TOML
cat > "$W/exws/pure_core/src/lib.pion" <<'PION'
#verify
pub fn add1(x : Int) -> Int {
  x + 1
}
PION
cat > "$W/exws/heavy_ui/pion.toml" <<TOML
[package]
name = "heavy_ui"
version = "0.1.0"

[dependencies]
missing_big_dep = { git = "$W/does_not_exist_960mb.git", branch = "main" }
TOML
cat > "$W/exws/heavy_ui/src/lib.pion" <<'PION'
pub fn ui_stub() -> Int { 1 }
PION
C_EX="$W/cache_ex_cold"
OUT=$(PION_CACHE_DIR="$C_EX" "$PIONC" extract-lean --out "$W/ex_out1" --pkg pure_core --json "$W/exws")
expect "$OUT" '"ok":true' "extract-lean --pkg pure_core skips unrelated member and [workspace.dependencies] git deps"
[ -f "$W/ex_out1/PureCore/Funs.lean" ] || fail "extract-lean --pkg pure_core did not write PureCore/Funs.lean"
cmp -s "$W/exws/pion.lock" "$W/exws_lock.orig" || fail "extract-lean --pkg pure_core modified workspace pion.lock"
OUT=$(PION_CACHE_DIR="$C_EX" "$PIONC" extract-lean --out "$W/ex_out2" --pkg=pure_core --locked --offline --json "$W/exws")
expect "$OUT" '"ok":true' "extract-lean --pkg=pure_core --locked --offline succeeds offline with workspace pion.lock"
cmp -s "$W/exws/pion.lock" "$W/exws_lock.orig" || fail "extract-lean --pkg=pure_core --locked --offline modified workspace pion.lock"
OUT=$(PION_CACHE_DIR="$C_EX" run_fail "$PIONC" extract-lean --out "$W/ex_out3" --pkg heavy_ui --json "$W/exws")
expect "$OUT" 'does_not_exist_960mb.git' "negative control: selecting heavy_ui tries to fetch its git dep"
OUT=$(PION_CACHE_DIR="$C_EX" run_fail "$PIONC" extract-lean --out "$W/ex_out4" --json "$W/exws")
expect "$OUT" 'does_not_exist_960mb.git' "negative control: full workspace extract-lean visits heavy_ui"

# Multi-pkg repeatable `--pkg` + CAS cache hit/invalidation/FunsExternal protection/corruption fail-open
mkdir -p "$W/exws2/shared_c/src" "$W/exws2/pkg_a/src" "$W/exws2/pkg_b/src" "$W/exws2/heavy_d/src"
cat > "$W/exws2/pion.toml" <<'TOML'
[workspace]
members = ["shared_c", "pkg_a", "pkg_b", "heavy_d"]
TOML
cat > "$W/exws2/shared_c/pion.toml" <<'TOML'
[package]
name = "shared_c"
version = "0.1.0"
TOML
cat > "$W/exws2/shared_c/src/lib.pion" <<'PION'
#verify
pub fn bump(x : Int) -> Int {
  x + 10
}
PION
cat > "$W/exws2/pkg_a/pion.toml" <<'TOML'
[package]
name = "pkg_a"
version = "0.1.0"

[dependencies]
shared_c = { path = "../shared_c" }
TOML
cat > "$W/exws2/pkg_a/src/lib.pion" <<'PION'
import "shared_c"

#verify
pub fn a_fn(x : Int) -> Int {
  shared_c::bump(x) + 1
}
PION
cat > "$W/exws2/pkg_b/pion.toml" <<'TOML'
[package]
name = "pkg_b"
version = "0.1.0"

[dependencies]
shared_c = { path = "../shared_c" }
TOML
cat > "$W/exws2/pkg_b/src/lib.pion" <<'PION'
import "shared_c"

#verify
pub fn b_fn(x : Int) -> Int {
  shared_c::bump(x) + 2
}
PION
cat > "$W/exws2/heavy_d/pion.toml" <<TOML
[package]
name = "heavy_d"
version = "0.1.0"

[dependencies]
missing_d = { git = "$W/does_not_exist_heavy_d.git", branch = "main" }
TOML
cat > "$W/exws2/heavy_d/src/lib.pion" <<'PION'
pub fn d_stub() -> Int { 0 }
PION

C_EX2="$W/cache_ex_multi"
# Cold multi-pkg extract (skips heavy_d)
OUT_MULTI_COLD=$(PION_CACHE_DIR="$C_EX2" PION_CAS_TRACE=1 "$PIONC" extract-lean --out "$W/ex2_multi" --pkg pkg_a --pkg pkg_b --json "$W/exws2" 2>"$W/ex2_cold.trace")
expect "$OUT_MULTI_COLD" '"ok":true' "multi-pkg extract-lean succeeds without loading heavy_d"
grep -q '\[cas\] extract-lean MISS' "$W/ex2_cold.trace" || fail "cold multi-pkg extract-lean must MISS: $(cat "$W/ex2_cold.trace")"
[ -f "$W/ex2_multi/PkgA/Funs.lean" ] && [ -f "$W/ex2_multi/PkgB/Funs.lean" ] && [ -f "$W/ex2_multi/SharedC/Funs.lean" ] || fail "multi-pkg missing expected .lean outputs"
[ ! -d "$W/ex2_multi/HeavyD" ] || fail "multi-pkg must not emit unselected heavy_d"

# Compare against two separate single-pkg runs: every emitted .lean file must be byte-identical
PION_CACHE_DIR="$W/cache_ex_sep" "$PIONC" extract-lean --out "$W/ex2_sep" --pkg pkg_a --json "$W/exws2" >/dev/null
PION_CACHE_DIR="$W/cache_ex_sep" "$PIONC" extract-lean --out "$W/ex2_sep" --pkg pkg_b --json "$W/exws2" >/dev/null
for rel in SharedC/Types.lean SharedC/Funs.lean SharedC/FunsExternal_Template.lean SharedC/FunsExternal.lean \
           PkgA/Types.lean PkgA/Funs.lean PkgA/FunsExternal_Template.lean PkgA/FunsExternal.lean \
           PkgB/Types.lean PkgB/Funs.lean PkgB/FunsExternal_Template.lean PkgB/FunsExternal.lean; do
  cmp -s "$W/ex2_multi/$rel" "$W/ex2_sep/$rel" || fail "multi-pkg output differs from separate single-pkg runs at $rel"
done

# Duplicate `--pkg pkg_a --pkg pkg_a` is idempotent
OUT_DUP_A=$(PION_CACHE_DIR="$W/cache_ex_sep" "$PIONC" extract-lean --out "$W/ex2_dup_a" --pkg pkg_a --pkg pkg_a --json "$W/exws2")
OUT_ONE_A=$(PION_CACHE_DIR="$W/cache_ex_sep" "$PIONC" extract-lean --out "$W/ex2_dup_a" --pkg pkg_a --json "$W/exws2")
[ "$OUT_DUP_A" = "$OUT_ONE_A" ] || fail "duplicate --pkg pkg_a --pkg pkg_a not idempotent"

# Empty / missing / flag-swallowing / unknown `--pkg` must fail with exit 1 and valid JSON when `--json` is passed
OUT_ERR=$(run_fail "$PIONC" extract-lean --out "$W/ex2_err" --pkg= --json "$W/exws2")
expect "$OUT_ERR" '"ok":false' "--pkg= --json must emit JSON error even when --json follows --pkg="
OUT_ERR=$(run_fail "$PIONC" extract-lean --out "$W/ex2_err" --package= --json "$W/exws2")
expect "$OUT_ERR" '"ok":false' "--package= --json must emit JSON error"
OUT_ERR=$(run_fail "$PIONC" extract-lean --out "$W/ex2_err" -p= --json "$W/exws2")
expect "$OUT_ERR" '"ok":false' "-p= --json must emit JSON error"
OUT_ERR=$(run_fail "$PIONC" extract-lean --out "$W/ex2_err" --pkg "" --json "$W/exws2")
expect "$OUT_ERR" '"ok":false' "--pkg empty --json must emit JSON error"
OUT_ERR=$(run_fail "$PIONC" extract-lean --out "$W/ex2_err" --pkg --json "$W/exws2")
expect "$OUT_ERR" '"ok":false' "--pkg --json must not swallow --json as package name"
run_fail "$PIONC" extract-lean --out "$W/ex2_err" "$W/exws2" --pkg >/dev/null
OUT_ERR=$(run_fail "$PIONC" extract-lean --out "$W/ex2_err" --pkg pkg_a --pkg no_such_pkg --json "$W/exws2")
expect "$OUT_ERR" '"ok":false' "unknown --pkg must emit JSON error"

# Warm CAS hit into cleaned out_dir (and reversed `--pkg` order shares same CAS entry)
rm -rf "$W/ex2_multi"
OUT_MULTI_WARM=$(PION_CACHE_DIR="$C_EX2" PION_CAS_TRACE=1 "$PIONC" extract-lean --out "$W/ex2_multi" --pkg pkg_b --pkg pkg_a --json "$W/exws2" 2>"$W/ex2_warm.trace")
grep -q '\[cas\] extract-lean HIT' "$W/ex2_warm.trace" || fail "warm multi-pkg extract-lean must HIT: $(cat "$W/ex2_warm.trace")"
[ "$OUT_MULTI_WARM" = "$OUT_MULTI_COLD" ] || fail "warm CAS --json output differs from cold"
for rel in SharedC/Funs.lean PkgA/Funs.lean PkgB/Funs.lean; do
  cmp -s "$W/ex2_multi/$rel" "$W/ex2_sep/$rel" || fail "warm CAS output differs at $rel"
done

# User edits to FunsExternal.lean must be preserved on CAS HIT
printf '\n-- user custom external proof\n' >> "$W/ex2_multi/PkgA/FunsExternal.lean"
cp "$W/ex2_multi/PkgA/FunsExternal.lean" "$W/ex2_user_ext.orig"
PION_CACHE_DIR="$C_EX2" PION_CAS_TRACE=1 "$PIONC" extract-lean --out "$W/ex2_multi" --pkg pkg_a --pkg pkg_b --json "$W/exws2" >/dev/null 2>"$W/ex2_ext.trace"
grep -q '\[cas\] extract-lean HIT' "$W/ex2_ext.trace" || fail "FunsExternal preservation run must HIT"
cmp -s "$W/ex2_multi/PkgA/FunsExternal.lean" "$W/ex2_user_ext.orig" || fail "CAS HIT overwrote user-edited FunsExternal.lean"

# Corrupting the .lcache file silently fails open, recomputes, and heals the cache
for f in "$C_EX2"/lean/*.lcache; do
  [ -f "$f" ] || fail "expected .lcache file in $C_EX2/lean"
  printf 'CORRUPTED_CACHE_DATA\n' > "$f"
done
rm -rf "$W/ex2_multi_heal"
OUT_HEAL=$(PION_CACHE_DIR="$C_EX2" PION_CAS_TRACE=1 "$PIONC" extract-lean --out "$W/ex2_multi_heal" --pkg pkg_a --pkg pkg_b --json "$W/exws2" 2>"$W/ex2_heal.trace")
grep -q '\[cas\] extract-lean MISS' "$W/ex2_heal.trace" || fail "corrupted .lcache must fail open (MISS): $(cat "$W/ex2_heal.trace")"
expect "$OUT_HEAL" '"ok":true' "corrupted .lcache recovery succeeds"
cmp -s "$W/ex2_multi_heal/PkgA/Funs.lean" "$W/ex2_sep/PkgA/Funs.lean" || fail "healed output differs"
PION_CACHE_DIR="$C_EX2" PION_CAS_TRACE=1 "$PIONC" extract-lean --out "$W/ex2_multi_heal" --pkg pkg_a --pkg pkg_b --json "$W/exws2" >/dev/null 2>"$W/ex2_healed_hit.trace"
grep -q '\[cas\] extract-lean HIT' "$W/ex2_healed_hit.trace" || fail "healed .lcache must HIT on next run"

# Modifying a transitive dependency source immediately invalidates the CAS entry
cat > "$W/exws2/shared_c/src/lib.pion" <<'PION'
#verify
pub fn bump(x : Int) -> Int {
  x + 42
}
PION
PION_CACHE_DIR="$C_EX2" PION_CAS_TRACE=1 "$PIONC" extract-lean --out "$W/ex2_multi_inv" --pkg pkg_a --pkg pkg_b --json "$W/exws2" >/dev/null 2>"$W/ex2_inv.trace"
grep -q '\[cas\] extract-lean MISS' "$W/ex2_inv.trace" || fail "edited dep must invalidate extract-lean CAS"
grep -q '42' "$W/ex2_multi_inv/SharedC/Funs.lean" || fail "invalidated extraction did not reflect edited dep"

# Single-file raw mode also uses CAS
cat > "$W/raw_v.pion" <<'PION'
#verify
pub fn raw_id(x : Int) -> Int { x }
PION
OUT_RAW1=$(PION_CACHE_DIR="$C_EX2" PION_CAS_TRACE=1 "$PIONC" extract-lean --out "$W/ex2_raw" --json "$W/raw_v.pion" 2>"$W/ex2_raw1.trace")
grep -q '\[cas\] extract-lean MISS' "$W/ex2_raw1.trace" || fail "raw mode first run must MISS"
rm -rf "$W/ex2_raw"
OUT_RAW2=$(PION_CACHE_DIR="$C_EX2" PION_CAS_TRACE=1 "$PIONC" extract-lean --out "$W/ex2_raw" --json "$W/raw_v.pion" 2>"$W/ex2_raw2.trace")
grep -q '\[cas\] extract-lean HIT' "$W/ex2_raw2.trace" || fail "raw mode second run must HIT"
[ "$OUT_RAW1" = "$OUT_RAW2" ] || fail "raw mode warm CAS --json differs from cold"
# Passing `--pkg` on a bare file (no pion.toml) must fail closed with JSON error
OUT_RAW_PKG=$(run_fail "$PIONC" extract-lean --out "$W/ex2_raw_err" --pkg nonexistent_pkg --json "$W/raw_v.pion")
expect "$OUT_RAW_PKG" '"ok":false' "bare file with --pkg must fail closed with JSON error"

# Two completely independent workspace members: `-p indep_a -p indep_b` vs `-p indep_b -p indep_a`
# must share the same canonical root order, JSON output, and CAS entry.
mkdir -p "$W/exws_indep/indep_a/src" "$W/exws_indep/indep_b/src"
cat > "$W/exws_indep/pion.toml" <<'TOML'
[workspace]
members = ["indep_a", "indep_b"]
TOML
cat > "$W/exws_indep/indep_a/pion.toml" <<'TOML'
[package]
name = "indep_a"
version = "0.1.0"
TOML
cat > "$W/exws_indep/indep_a/src/lib.pion" <<'PION'
#verify
pub fn fa(x : Int) -> Int { x + 1 }
PION
cat > "$W/exws_indep/indep_b/pion.toml" <<'TOML'
[package]
name = "indep_b"
version = "0.1.0"
TOML
cat > "$W/exws_indep/indep_b/src/lib.pion" <<'PION'
#verify
pub fn fb(x : Int) -> Int { x + 2 }
PION
C_INDEP="$W/cache_ex_indep"
OUT_AB=$(PION_CACHE_DIR="$C_INDEP" PION_CAS_TRACE=1 "$PIONC" extract-lean --out "$W/ex_indep" -p indep_a -p indep_b --json "$W/exws_indep" 2>"$W/ex_ab.trace")
grep -q '\[cas\] extract-lean MISS' "$W/ex_ab.trace" || fail "indep -p a -p b must MISS"
rm -rf "$W/ex_indep"
OUT_BA=$(PION_CACHE_DIR="$C_INDEP" PION_CAS_TRACE=1 "$PIONC" extract-lean --out "$W/ex_indep" -p indep_b -p indep_a --json "$W/exws_indep" 2>"$W/ex_ba.trace")
grep -q '\[cas\] extract-lean HIT' "$W/ex_ba.trace" || fail "indep -p b -p a must HIT same CAS entry: $(cat "$W/ex_ba.trace")"
[ "$OUT_AB" = "$OUT_BA" ] || fail "indep -p a -p b vs -p b -p a JSON output differs"
) > "$W/group3.log" 2>&1 &
GROUP_PIDS="$GROUP_PIDS $!"

# === Group 4: Batched shallow fetch + sparse monorepo checkout & incremental sealing ===
(
set -eu
# Build a multi-commit monorepo with:
# - root .gitattributes (`*.data eol=crlf`) to verify byte-identical line endings in sparse vs full
# - root [workspace] declaring workspace.dependencies
# - packages/a -> pure-Pion package depending on workspace dep `base` (packages/base)
# - packages/base -> pure-Pion leaf package
# - packages/b -> pure-Pion sibling (must NOT be checked out when only packages/a is requested!)
# - packages/unused -> unrelated sibling (must NOT be checked out!)
# - packages/cnative -> C-link package with header-transitive ../../ccommon/add.h (verified sparse + ccommon/add.h!)
# - packages/cimport -> C-link package with #import "../../ccommon/add.h" (verified sparse + ccommon/add.h!)
# - packages/sympkg -> symlink to ../../base/src/lib.pion (must fall back to checkouts/<rev>!)
MREPO="$W/sparse_mono"
mkdir -p "$MREPO/packages/a/src" "$MREPO/packages/base/src" "$MREPO/packages/b/src" \
         "$MREPO/packages/unused/src" "$MREPO/packages/ccommon" \
         "$MREPO/packages/cnative/src" "$MREPO/packages/cnative/native" \
         "$MREPO/packages/cimport/src" "$MREPO/packages/cimport/native" \
         "$MREPO/packages/sympkg/src"
printf '*.data eol=crlf\n' > "$MREPO/.gitattributes"
cat > "$MREPO/pion.toml" <<'TOML'
[workspace]
members = ["packages/*"]

[workspace.dependencies]
base = { path = "packages/base" }
TOML
cat > "$MREPO/packages/base/pion.toml" <<'TOML'
[package]
name = "base"
version = "0.1.0"
TOML
cat > "$MREPO/packages/base/src/lib.pion" <<'PION'
pub fn base_val() -> Int { 10 }
PION
cat > "$MREPO/packages/a/pion.toml" <<'TOML'
[package]
name = "a"
version = "0.1.0"

[dependencies]
base = { workspace = true }
TOML
printf 'line1\nline2\n' > "$MREPO/packages/a/sample.data"
cat > "$MREPO/packages/a/src/lib.pion" <<'PION'
import "base"
pub fn a_val() -> Int { base::base_val() + 7 }
PION
cat > "$MREPO/packages/b/pion.toml" <<'TOML'
[package]
name = "b"
version = "0.1.0"
TOML
cat > "$MREPO/packages/b/src/lib.pion" <<'PION'
pub fn b_val() -> Int { 23 }
PION
cat > "$MREPO/packages/unused/pion.toml" <<'TOML'
[package]
name = "unused"
version = "0.1.0"
TOML
cat > "$MREPO/packages/unused/src/lib.pion" <<'PION'
pub fn unused_val() -> Int { 999 }
PION
cat > "$MREPO/packages/ccommon/add.h" <<'H'
#pragma once
#include <stdint.h>
static inline int64_t ccommon_add(int64_t x) { return x + 7; }
H
cat > "$MREPO/packages/cnative/pion.toml" <<'TOML'
[package]
name = "cnative"
version = "0.1.0"

[link]
c_sources = ["native/c.c"]
TOML
cat > "$MREPO/packages/cnative/native/c.h" <<'H'
#pragma once
#include "../../ccommon/add.h"
H
cat > "$MREPO/packages/cnative/native/c.c" <<'C'
#include "c.h"
int64_t cnative_add(int64_t x) { return ccommon_add(x); }
C
cat > "$MREPO/packages/cnative/src/lib.pion" <<'PION'
extern "C" fn cnative_add(x : Int) -> Int
pub fn cnative_val() -> Int { unsafe { cnative_add(11) } }
PION
cat > "$MREPO/packages/cimport/pion.toml" <<'TOML'
[package]
name = "cimport"
version = "0.1.0"

[link]
c_sources = ["native/d.c"]
TOML
cat > "$MREPO/packages/cimport/native/d.c" <<'C'
#import "../../ccommon/add.h"
int64_t cimport_add(int64_t x) { return ccommon_add(x); }
C
cat > "$MREPO/packages/cimport/src/lib.pion" <<'PION'
extern "C" fn cimport_add(x : Int) -> Int
pub fn cimport_val() -> Int { unsafe { cimport_add(12) } }
PION
cat > "$MREPO/packages/sympkg/pion.toml" <<'TOML'
[package]
name = "sympkg"
version = "0.1.0"
TOML
ln -s ../../base/src/lib.pion "$MREPO/packages/sympkg/src/lib.pion"

git -C "$MREPO" init -q -b main
git -C "$MREPO" config user.email "ci@example.com"
git -C "$MREPO" config user.name "ci"
git -C "$MREPO" add .
git -C "$MREPO" commit -q -m "rev1"
REV1=$(git -C "$MREPO" rev-parse HEAD)
git -C "$MREPO" tag a-v0.1.0

# Commit 2: bump packages/b to test batched multi-commit locked fetch (REV1 + REV2 in 1 fetch!)
cat > "$MREPO/packages/b/src/lib.pion" <<'PION'
pub fn b_val() -> Int { 29 }
PION
git -C "$MREPO" add packages/b/src/lib.pion
git -C "$MREPO" commit -q -m "rev2"
REV2=$(git -C "$MREPO" rev-parse HEAD)
git -C "$MREPO" tag b-v0.2.0

# Separate repo for sparse + full checkout coexistence at the same rev
UPREPO="$W/upgrade_mono"
mkdir -p "$UPREPO/src" "$UPREPO/sub/src" "$UPREPO/other/src"
cat > "$UPREPO/pion.toml" <<'TOML'
[package]
name = "uproot"
version = "0.1.0"
TOML
cat > "$UPREPO/src/lib.pion" <<'PION'
pub fn uproot_val() -> Int { 55 }
PION
cat > "$UPREPO/sub/pion.toml" <<'TOML'
[package]
name = "upsub"
version = "0.1.0"
TOML
cat > "$UPREPO/sub/src/lib.pion" <<'PION'
pub fn upsub_val() -> Int { 44 }
PION
cat > "$UPREPO/other/pion.toml" <<'TOML'
[package]
name = "upother"
version = "0.1.0"
TOML
cat > "$UPREPO/other/src/lib.pion" <<'PION'
pub fn upother_val() -> Int { 66 }
PION
git -C "$UPREPO" init -q -b main
git -C "$UPREPO" config user.email "ci@example.com"
git -C "$UPREPO" config user.name "ci"
git -C "$UPREPO" add .
git -C "$UPREPO" commit -q -m "up1"
UPREV=$(git -C "$UPREPO" rev-parse HEAD)

# 1. Pure-Pion packages/a @ REV1 lands in sparse/<rev> (leaving checkouts/<rev> untouched for old pionc!),
#    excludes packages/b & packages/unused, includes workspace pion.toml + packages/base + .gitattributes (CRLF!).
C_SP="$W/cache_sparse"
mkdir -p "$W/sp_app1/src"
cat > "$W/sp_app1/pion.toml" <<TOML
[package]
name = "sp_app1"
version = "0.1.0"

[dependencies]
a = { git = "$MREPO", tag = "a-v0.1.0", subdir = "packages/a" }
TOML
cat > "$W/sp_app1/src/main.pion" <<'PION'
import "a"
pub fn main(world : World) -> Int {
  io_println(world, a::a_val().to_string())
  0
}
PION
OUT=$(PION_CACHE_DIR="$C_SP" "$PIONC" run "$W/sp_app1")
[ "$OUT" = "17" ] || fail "sparse app1 expected 17, got: $OUT"
SP1="$C_SP/git/sparse/$REV1"
FULL1="$C_SP/git/checkouts/$REV1"
[ ! -e "$FULL1" ] || fail "pure-Pion sparse checkout must not populate checkouts/<rev>"
[ -f "$SP1/packages/a/pion.toml" ] || fail "sparse checkout missing packages/a"
[ -f "$SP1/packages/base/pion.toml" ] || fail "sparse checkout missing transitive workspace path dep packages/base"
[ -f "$SP1/pion.toml" ] || fail "sparse checkout missing ancestor workspace pion.toml"
[ -f "$SP1/.gitattributes" ] || fail "sparse checkout missing ancestor .gitattributes"
python3 -c 'import sys; b=open(sys.argv[1],"rb").read(); assert b==b"line1\r\nline2\r\n", repr(b)' "$SP1/packages/a/sample.data" \
  || fail "sparse checkout ignored root .gitattributes eol=crlf"
[ ! -e "$SP1/packages/b" ] || fail "sparse checkout leaked unrelated sibling packages/b"
[ ! -e "$SP1/packages/unused" ] || fail "sparse checkout leaked unrelated sibling packages/unused"
[ ! -e "$SP1/.git" ] || fail "sparse checkout left .git directory behind"
grep -qx 'sub:packages/a' "$SP1.ro" || fail "expected sub:packages/a in $SP1.ro, got: $(cat "$SP1.ro")"

# 2. Deleting sparse/<rev>.ro must NEVER promote sparse/<rev> to full "1": re-running a seals only sub:packages/a,
#    and then packages/b at the SAME REV1 under --locked --offline merges cleanly!
rm -f "$SP1.ro"
OUT=$(PION_CACHE_DIR="$C_SP" "$PIONC" run --locked --offline "$W/sp_app1")
[ "$OUT" = "17" ] || fail "unsealed sparse recovery app1 expected 17, got: $OUT"
! grep -qx '1' "$SP1.ro" || fail "unsealed sparse/<rev> was wrongly promoted to full '1'"
grep -qx 'sub:packages/a' "$SP1.ro" || fail "unsealed sparse recovery missing sub:packages/a"

mkdir -p "$W/sp_app2/src"
cat > "$W/sp_app2/pion.toml" <<TOML
[package]
name = "sp_app2"
version = "0.1.0"

[dependencies]
b = { git = "$MREPO", tag = "a-v0.1.0", subdir = "packages/b" }
TOML
cat > "$W/sp_app2/pion.lock" <<TOML
version = 1

[[package]]
name = "b"
git = "$MREPO"
ref = "tag:a-v0.1.0"
rev = "$REV1"
subdir = "packages/b"
TOML
cat > "$W/sp_app2/src/main.pion" <<'PION'
import "b"
pub fn main(world : World) -> Int {
  io_println(world, b::b_val().to_string())
  0
}
PION
OUT=$(PION_CACHE_DIR="$C_SP" "$PIONC" run --locked --offline "$W/sp_app2")
[ "$OUT" = "23" ] || fail "incremental offline sparse app2 expected 23, got: $OUT"
[ -f "$SP1/packages/a/pion.toml" ] || fail "incremental merge disturbed packages/a"
[ -f "$SP1/packages/b/pion.toml" ] || fail "incremental merge missing packages/b"
[ ! -e "$SP1/packages/unused" ] || fail "incremental merge leaked packages/unused"
grep -qx 'sub:packages/a' "$SP1.ro" || fail "incremental merge dropped sub:packages/a from $SP1.ro"
grep -qx 'sub:packages/b' "$SP1.ro" || fail "incremental merge missing sub:packages/b in $SP1.ro"

# 3. Native C-link packages (header-transitive ../ include & #import ../) land in sparse/<rev>
#    with ccommon/add.h, leave out packages/unused, never create checkouts/<rev>, and merge cleanly
#    with pure-Pion packages/a at the same rev (preserving .gitattributes CRLF bytes)!
mkdir -p "$W/sp_cnative/src" "$W/sp_cimport/src"
cat > "$W/sp_cnative/pion.toml" <<TOML
[package]
name = "sp_cnative"
version = "0.1.0"

[dependencies]
cnative = { git = "$MREPO", tag = "a-v0.1.0", subdir = "packages/cnative" }

[native]
allow_deps = ["cnative"]
TOML
cat > "$W/sp_cnative/src/main.pion" <<'PION'
import "cnative"
pub fn main(world : World) -> Int {
  io_println(world, cnative::cnative_val().to_string())
  0
}
PION
C_CNAT="$W/cache_cnative"
OUT=$(PION_CACHE_DIR="$C_CNAT" "$PIONC" run "$W/sp_cnative")
[ "$OUT" = "18" ] || fail "cnative sparse expected 18, got: $OUT"
SP_CNAT="$C_CNAT/git/sparse/$REV1"
[ ! -e "$C_CNAT/git/checkouts/$REV1" ] || fail "cnative must not create checkouts/<rev>"
[ -f "$SP_CNAT/packages/cnative/pion.toml" ] || fail "cnative sparse missing packages/cnative"
[ -f "$SP_CNAT/packages/ccommon/add.h" ] || fail "cnative sparse missing transitive packages/ccommon/add.h"
[ ! -e "$SP_CNAT/packages/unused/pion.toml" ] || fail "cnative sparse leaked packages/unused"
[ -f "$SP_CNAT/.gitattributes" ] || fail "cnative sparse missing root .gitattributes"
grep -qx 'sub:packages/cnative' "$SP_CNAT.ro" || fail "expected sub:packages/cnative in $SP_CNAT.ro, got: $(cat "$SP_CNAT.ro")"
# Incremental same-rev merge: pure-Pion packages/a onto cnative sparse checkout (--locked --offline)
mkdir -p "$W/sp_cnat_merge_a/src"
cat > "$W/sp_cnat_merge_a/pion.toml" <<TOML
[package]
name = "sp_cnat_merge_a"
version = "0.1.0"

[dependencies]
a = { git = "$MREPO", tag = "a-v0.1.0", subdir = "packages/a" }
TOML
cat > "$W/sp_cnat_merge_a/pion.lock" <<TOML
version = 1

[[package]]
name = "a"
git = "$MREPO"
ref = "tag:a-v0.1.0"
rev = "$REV1"
subdir = "packages/a"
TOML
cat > "$W/sp_cnat_merge_a/src/main.pion" <<'PION'
import "a"
pub fn main(world : World) -> Int {
  io_println(world, a::a_val().to_string())
  0
}
PION
OUT=$(PION_CACHE_DIR="$C_CNAT" "$PIONC" run --locked --offline "$W/sp_cnat_merge_a")
[ "$OUT" = "17" ] || fail "incremental merge a onto cnative expected 17, got: $OUT"
[ ! -e "$C_CNAT/git/checkouts/$REV1" ] || fail "incremental merge promoted cnative to checkouts/<rev>"
[ -f "$SP_CNAT/packages/ccommon/add.h" ] || fail "incremental merge disturbed packages/ccommon/add.h"
[ ! -e "$SP_CNAT/packages/unused/pion.toml" ] || fail "incremental merge leaked packages/unused"
grep -qx 'sub:packages/cnative' "$SP_CNAT.ro" || fail "incremental merge dropped sub:packages/cnative"
grep -qx 'sub:packages/a' "$SP_CNAT.ro" || fail "incremental merge missing sub:packages/a"
python3 -c 'import sys; b=open(sys.argv[1],"rb").read(); assert b==b"line1\r\nline2\r\n", repr(b)' "$SP_CNAT/packages/a/sample.data" \
  || fail "merged cnative+a sparse checkout ignored root .gitattributes eol=crlf"

cat > "$W/sp_cimport/pion.toml" <<TOML
[package]
name = "sp_cimport"
version = "0.1.0"

[dependencies]
cimport = { git = "$MREPO", tag = "a-v0.1.0", subdir = "packages/cimport" }

[native]
allow_deps = ["cimport"]
TOML
cat > "$W/sp_cimport/src/main.pion" <<'PION'
import "cimport"
pub fn main(world : World) -> Int {
  io_println(world, cimport::cimport_val().to_string())
  0
}
PION
C_CIMP="$W/cache_cimport"
OUT=$(PION_CACHE_DIR="$C_CIMP" "$PIONC" run "$W/sp_cimport")
[ "$OUT" = "19" ] || fail "cimport sparse expected 19, got: $OUT"
SP_CIMP="$C_CIMP/git/sparse/$REV1"
[ ! -e "$C_CIMP/git/checkouts/$REV1" ] || fail "cimport must not create checkouts/<rev>"
[ -f "$SP_CIMP/packages/ccommon/add.h" ] || fail "cimport sparse missing packages/ccommon/add.h"
[ ! -e "$SP_CIMP/packages/unused/pion.toml" ] || fail "cimport sparse leaked packages/unused"
grep -qx 'sub:packages/cimport' "$SP_CIMP.ro" || fail "expected sub:packages/cimport in $SP_CIMP.ro"

# 3b. Next to native code a sparse checkout holds every file and directory of the commit but Pion sources
#     and manifests of other packages: whatever C, an assembler or a linker looks up, it finds the same.
NATREPO="$W/nat_mono"
mkdir -p "$NATREPO/pk/shared/a" "$NATREPO/pk/onlypion/src" "$NATREPO/tools"
printf '#define FLAG 1\n' > "$NATREPO/pk/shared/flag.h"
printf '\007' > "$NATREPO/pk/shared/blob.bin"
printf '*.txt text eol=crlf\n' > "$NATREPO/pk/shared/.gitattributes"
printf 'one\ntwo\n' > "$NATREPO/pk/shared/with space.txt"
printf 'pub fn u() -> Int { 0 }\n' > "$NATREPO/pk/onlypion/src/lib.pion"
printf '[package]\nname = "onlypion"\nversion = "0.1.0"\n' > "$NATREPO/pk/onlypion/pion.toml"
printf '#!/bin/sh\n' > "$NATREPO/tools/run.sh"
nat_pkg() { # nat_pkg <name> <manifest text>, C source on stdin
  mkdir -p "$NATREPO/pk/$1/src" "$NATREPO/pk/$1/n"
  printf '[package]\nname = "%s"\nversion = "0.1.0"\n%b\n' "$1" "$2" > "$NATREPO/pk/$1/pion.toml"
  cat > "$NATREPO/pk/$1/n/f.c"
  printf 'pub fn pkg_val() -> Int { 1 }\n' > "$NATREPO/pk/$1/src/lib.pion"
}
nat_c_pkg() { # the same with n/f.c compiled, defining <name>_c
  nat_pkg "$1" "[link]\nc_sources = [\"n/f.c\"]\ncc_flags = [$2]"
  printf 'extern "C" fn %s_c() -> Int\npub fn pkg_val() -> Int { unsafe { %s_c() } }\n' "$1" "$1" > "$NATREPO/pk/$1/src/lib.pion"
}
nat_c_pkg n_c89 '"-std=c89"' <<'C'
#if 4 //**/ 2 && __has_include("../../shared/flag.h")
long long n_c89_c(void) { return 1; }
#else
long long n_c89_c(void) { return 0; }
#endif
C
nat_c_pkg n_paste '' <<'C'
#define S_defined
#define CALL(x) S_##x ("../../shared/flag.h")
#if CALL(defined __has_include)
long long n_paste_c(void) { return 1; }
#else
long long n_paste_c(void) { return 0; }
#endif
C
nat_c_pkg n_pragma '' <<'C'
#pragma GCC dependency "../../shared/flag.h"
long long n_pragma_c(void) { return 1; }
C
nat_c_pkg n_macro '' <<'C'
#define H "../../shared/flag.h"
#include H
long long n_macro_c(void) { return FLAG; }
C
# Through a directory that holds nothing but Pion files.
nat_c_pkg n_walk '' <<'C'
#if __has_include("../../onlypion/src/../../shared/flag.h")
long long n_walk_c(void) { return 1; }
#else
long long n_walk_c(void) { return 0; }
#endif
C
nat_asm() { # nat_asm <name> <directive>
  cat <<C
#define S2(x) #x
#define S(x) S2(x)
#define NONE
__asm__(".data\n.globl " S(__USER_LABEL_PREFIX__) "$1_b\n" S(__USER_LABEL_PREFIX__) "$1_b:\n" $2 " \"../../shared/blob.bin\"\n.text\n");
extern const unsigned char $1_b[];
long long $1_c(void) { return $1_b[0]; }
C
}
nat_asm n_incbin '".incbin"' | nat_c_pkg n_incbin '"-In"'
nat_asm n_split '".inc" NONE "bin"' | nat_c_pkg n_split '"-In"'
# Clang for an MSVC target finds the `cfg.h` next to a header further up the include chain.
nat_c_pkg n_chain '"-Iinc"' <<'C'
#include "../../shared/a/c.h"
long long n_chain_c(void) { return CFG; }
C
mkdir -p "$NATREPO/pk/n_chain/inc"
printf '#include "../../n_chain/n/z.h"\n' > "$NATREPO/pk/shared/a/c.h"
printf '#define CFG 2\n' > "$NATREPO/pk/shared/a/cfg.h"
printf '#include "cfg.h"\n' > "$NATREPO/pk/n_chain/n/z.h"
printf '#define CFG 1\n' > "$NATREPO/pk/n_chain/inc/cfg.h"
# Every manifest field that makes a build read files, on its own, for any platform and for tests only.
NAT_FIELDS=""
nat_field() { NAT_FIELDS="$NAT_FIELDS $1"; nat_pkg "$1" "$2" < /dev/null; }
nat_field f_objects '[link.windows]\nobjects = ["../shared/x.o"]'
nat_field f_flags '[link.windows]\nflags = ["-Wl,-T,../shared/x.ld"]'
nat_field f_rc '[link.windows]\nrc_sources = ["n/app.rc"]'
nat_field f_search '[link.windows]\nsearch_paths = ["../shared"]'
nat_field f_rpath '[link.windows]\nrpaths = ["$ORIGIN"]'
nat_field f_cc_flags '[link.windows]\ncc_flags = ["-I../shared"]'
nat_field f_lib_path '[link.windows]\nlibs = ["../shared/x"]'
nat_field f_dep '[link.dep.other]\ncc_flags = ["-DX=1"]'
nat_field f_dep_prebuilt '[link.dep.other]\nprebuilt = "x"'
nat_field f_prebuilt "[prebuilt.x.amd64_win]\nurl = \"https://example.com/x.tar.xz\"\nsha256 = \"$(printf '%064d' 0)\""
nat_field f_test '[link.test]\nc_sources = ["n/f.c"]'
nat_field f_unknown '[some.table]\nkey = "../shared/flag.h"'
nat_field f_via_dep '[dependencies]\nn_macro = { path = "../n_macro" }'
nat_field f_link_file '[link.windows]\nlibs = ["m"]\nobjects = ["n/x.o"]'
# No file is read for these: only the package itself.
nat_pkg p_plain '' < /dev/null
nat_pkg p_libs '[link]\nlibs = ["m"]\n\n[link.macos]\nframeworks = ["Foundation"]' < /dev/null
nat_pkg p_link '' < /dev/null
# Symlinks that lead to something a sparse checkout does not hold.
nat_pkg w_link_dir '[link.windows]\nobjects = ["n/x.o"]' < /dev/null
nat_pkg w_link_pion '[link.windows]\nobjects = ["n/x.o"]' < /dev/null
nat_pkg w_link_pure '' < /dev/null

$G -C "$NATREPO" init -q
git -C "$NATREPO" config core.ignorecase false
$G -C "$NATREPO" add .
nat_entry() { git -C "$NATREPO" update-index --add --cacheinfo "$1,$2,$3"; } # <mode> <oid> <path>
nat_blob() { printf '%s' "$1" | git -C "$NATREPO" hash-object -w --stdin; }
# Index entries, so that a system without these kinds of file tests them too.
nat_entry 100755 "$(git -C "$NATREPO" rev-parse :tools/run.sh)" tools/run.sh
nat_entry 100644 "$(nat_blob upper)" pk/shared/Twin.h
nat_entry 100644 "$(nat_blob lower)" pk/shared/twin.h
nat_entry 160000 1111111111111111111111111111111111111111 vendor/sub
nat_entry 120000 "$(nat_blob ../shared/flag.h)" pk/links/file.h
nat_entry 120000 "$(nat_blob ../shared)" pk/links/dir
nat_entry 120000 "$(nat_blob ../no/such)" pk/links/dangling
nat_entry 120000 "$(nat_blob ../../shared/flag.h)" pk/f_link_file/n/flag.h
nat_entry 120000 "$(nat_blob ../n)" pk/p_link/src/n
nat_entry 120000 "$(nat_blob ../../shared)" pk/w_link_dir/n/dir
nat_entry 120000 "$(nat_blob ../../onlypion/src/lib.pion)" pk/w_link_pion/n/lib.pion
nat_entry 120000 "$(nat_blob ../../shared/flag.h)" pk/w_link_pure/n/flag.h
$G -C "$NATREPO" commit -q -m nat1
NATREV=$(git -C "$NATREPO" rev-parse HEAD)
nat_entry 100644 "$(nat_blob x)" pk/odd.pion/x.h
$G -C "$NATREPO" commit -q -m nat2
NATREV2=$(git -C "$NATREPO" rev-parse HEAD)
# Directories that differ only in case: next to n_macro, and two packages.
git -C "$NATREPO" rm -q --cached pk/odd.pion/x.h
nat_entry 100644 "$(nat_blob '#define FLAG 9')" pk/N_Macro/n/other.h
nat_entry 100644 "$(git -C "$NATREPO" rev-parse :pk/p_plain/src/lib.pion)" pk/P_Plain/src/lib.pion
nat_entry 100644 "$(printf '[package]\nname = "p_twin"\nversion = "0.1.0"\n' | git -C "$NATREPO" hash-object -w --stdin)" pk/P_Plain/pion.toml
$G -C "$NATREPO" commit -q -m nat3
NATREV3=$(git -C "$NATREPO" rev-parse HEAD)
mkdir -p "$W/nat_whole"
GIT_INDEX_FILE="$W/nat_whole.idx" git --git-dir "$NATREPO/.git" --work-tree "$W/nat_whole" checkout -q "$NATREV" -- .

nat_app() { # nat_app <pkg> [<rev>]
  mkdir -p "$W/nat_$1/src"
  printf '[package]\nname = "app"\nversion = "0.1.0"\n[dependencies]\n%s = { git = "%s", rev = "%s", subdir = "pk/%s" }\n[native]\nallow_deps = ["%s", "n_macro"]\n' \
    "$1" "$NATREPO" "${2:-$NATREV}" "$1" "$1" > "$W/nat_$1/pion.toml"
  printf 'import "%s"\npub fn main(world : World) -> Int {\n  io_println(world, %s::pkg_val().to_string())\n  0\n}\n' "$1" "$1" > "$W/nat_$1/src/main.pion"
}
cat > "$W/nat_same.py" <<'PY'
# The sparse checkout is the whole one without the Pion files of packages outside the closure.
import os, sys
def tree(root):
    out = {}
    for d, dirs, files in os.walk(root):
        for n in dirs + files:
            p = os.path.join(d, n)
            rel = os.path.relpath(p, root).replace(os.sep, "/")
            if os.path.islink(p):
                out[rel] = ("link", os.readlink(p))
            elif os.path.isdir(p):
                out[rel] = ("dir",)
            else:
                out[rel] = ("file", bool(os.stat(p).st_mode & 0o100), open(p, "rb").read())
    return out
def check(whole, sparse_dir, closure):
    sparse = tree(sparse_dir)
    want = {p: e for p, e in whole.items()
            if e[0] == "dir" or not (p.endswith(".pion") or p.rsplit("/", 1)[-1] == "pion.toml")
            or any(p.startswith(c + "/") for c in closure)}
    bad = sorted(p for p in set(want) | set(sparse) if want.get(p) != sparse.get(p))
    assert not bad, (closure, [(p, want.get(p), sparse.get(p)) for p in bad[:8]])
    for p in ("vendor/sub", "pk/onlypion/src", "pk/shared/flag.h", "tools/run.sh"):
        assert p in sparse, (closure, p)
if sys.argv[1] == "--batch":
    whole = tree(sys.argv[2])
    with open(sys.argv[3], "r", encoding="utf-8") as fh:
        for line in fh:
            line = line.rstrip("\n")
            if not line:
                continue
            sparse_dir, *closure = line.split("\t")
            check(whole, sparse_dir, closure)
else:
    check(tree(sys.argv[1]), sys.argv[2], sys.argv[3:])
PY
nat_sparse() { # nat_sparse <pkg> [<other closure dir>...]
  NAT_SP="$W/cache_$1/git/sparse/$NATREV"
  [ ! -e "$W/cache_$1/git/checkouts/$NATREV" ] || fail "$1 must stay sparse"
  grep -qx "sub:pk/$1" "$NAT_SP.ro" || fail "$1 seal missing"
  NAT_CL="pk/$1"; shift
  if [ -n "${NAT_BATCH:-}" ]; then
    printf '%s\t%s' "$NAT_SP" "$NAT_CL" >> "$W/nat_batch.tsv"
    for NAT_EX in "$@"; do printf '\t%s' "$NAT_EX" >> "$W/nat_batch.tsv"; done
    printf '\n' >> "$W/nat_batch.tsv"
  else
    python3 -S "$W/nat_same.py" "$W/nat_whole" "$NAT_SP" "$NAT_CL" "$@" || fail "$NAT_CL: the sparse checkout differs from the whole one"
  fi
}
nat_sparse_flush() {
  if [ -s "$W/nat_batch.tsv" ]; then
    python3 -S "$W/nat_same.py" --batch "$W/nat_whole" "$W/nat_batch.tsv" || fail "a sparse checkout differs from the whole one"
    : > "$W/nat_batch.tsv"
  fi
}
nat_run() { # nat_run <pkg>
  nat_app "$1"
  PION_CACHE_DIR="$W/cache_$1" "$PIONC" run "$W/nat_$1" > "$W/nat_$1.out" 2> "$W/nat_$1.err" || echo "$1: $(cat "$W/nat_$1.err")" >> "$W/nat.bad"
}
nat_fetch() { # nat_fetch <pkg>
  nat_app "$1"
  PION_CACHE_DIR="$W/cache_$1" "$PIONC" fetch --json "$W/nat_$1" > "$W/nat_$1.out" || echo "$1: $(cat "$W/nat_$1.out")" >> "$W/nat.bad"
}
nat_each() { # nat_each <function> <pkg>...: four at a time
  NAT_FN=$1; NAT_N=0; shift
  for NAT in "$@"; do
    "$NAT_FN" "$NAT" &
    NAT_N=$((NAT_N + 1))
    [ $((NAT_N % 4)) != 0 ] || wait
  done
  wait
  [ ! -s "$W/nat.bad" ] || fail "$(cat "$W/nat.bad")"
}
case "$(uname -s)" in Darwin|Linux) NAT_ASM="n_incbin n_split" ;; *) NAT_ASM="" ;; esac
NAT_RUN="n_c89 n_paste n_pragma n_macro n_walk n_chain $NAT_ASM"
nat_each nat_run $NAT_RUN
NAT_BATCH=1; : > "$W/nat_batch.tsv"
for NAT in $NAT_RUN; do
  case "$NAT" in n_incbin|n_split) NAT_WANT=7 ;; *) NAT_WANT=1 ;; esac
  OUT=$(cat "$W/nat_$NAT.out")
  [ "$OUT" = "$NAT_WANT" ] || fail "$NAT expected $NAT_WANT, got: $OUT"
  nat_sparse "$NAT"
done
nat_sparse_flush; NAT_BATCH=""
if command -v clang > /dev/null 2>&1; then
  for NAT_ROOT in "$W/nat_whole" "$W/cache_n_chain/git/sparse/$NATREV"; do
    clang --target=x86_64-pc-windows-msvc -w -nostdinc -I"$NAT_ROOT/pk/n_chain/inc" -E -P "$NAT_ROOT/pk/n_chain/n/f.c" > "$W/nat_chain.i" ||
      fail "n_chain does not preprocess for an MSVC target in $NAT_ROOT"
    grep -q 'return 2;' "$W/nat_chain.i" || fail "n_chain for an MSVC target took another cfg.h in $NAT_ROOT: $(cat "$W/nat_chain.i")"
  done
fi
nat_each nat_fetch $NAT_FIELDS p_plain p_libs p_link w_link_dir w_link_pion w_link_pure
NAT_BATCH=1; : > "$W/nat_batch.tsv"
for NAT in $NAT_FIELDS; do
  if [ "$NAT" = f_via_dep ]; then nat_sparse "$NAT" pk/n_macro; else nat_sparse "$NAT"; fi
done
nat_sparse_flush; NAT_BATCH=""
for NAT in p_plain p_libs p_link; do
  [ ! -e "$W/cache_$NAT/git/checkouts/$NATREV" ] || fail "$NAT must stay sparse"
  OUT=$(ls "$W/cache_$NAT/git/sparse/$NATREV" "$W/cache_$NAT/git/sparse/$NATREV/pk" | grep -v ':$' | tr -s '\n' ' ')
  [ "$OUT" = "pk $NAT " ] || fail "$NAT took more than its own directory: $OUT"
done
# A directory named like a Pion source, next to native code.
nat_app n_macro "$NATREV2"
PION_CACHE_DIR="$W/cache_n_macro" "$PIONC" fetch --json "$W/nat_n_macro" > "$W/nat.json" || fail "n_macro at the second commit: $(cat "$W/nat.json")"
for NAT in "w_link_dir $NATREV" "w_link_pion $NATREV" "w_link_pure $NATREV" "n_macro $NATREV2"; do
  NAT_REV=${NAT#* }
  NAT=${NAT% *}
  [ ! -e "$W/cache_$NAT/git/sparse/$NAT_REV" ] || fail "$NAT must take the whole commit"
  [ -f "$W/cache_$NAT/git/checkouts/$NAT_REV/pk/onlypion/pion.toml" ] || fail "$NAT: whole checkout is incomplete"
done
# Two directories that differ only in case are never mixed: an error where the file system makes them one.
nat_twin() { # nat_twin <name> <text of the error>
  if PION_CACHE_DIR="$W/cache_twin_$1" "$PIONC" fetch "$W/nat_twin_$1" > "$W/twin.out" 2>&1; then
    [ ! -e "$W/NAT_MONO" ] || fail "$1: mixed two directories: $(cat "$W/twin.out")"
  else
    [ -e "$W/NAT_MONO" ] || fail "$1: fails on a case-sensitive file system: $(cat "$W/twin.out")"
    grep -q "$2" "$W/twin.out" || fail "$1: another error: $(cat "$W/twin.out")"
  fi
}
(W="$W/twin"; nat_app n_macro "$NATREV3")
mv "$W/twin/nat_n_macro" "$W/nat_twin_native"
nat_twin native '`pk/N_Macro` and `pk/n_macro` differ only in case'
(W="$W/twin"; nat_app p_plain "$NATREV3")
mv "$W/twin/nat_p_plain" "$W/nat_twin_pure"
nat_twin_app() {
  printf '[package]\nname = "app"\nversion = "0.1.0"\n[dependencies]\np_plain = { git = "%s", rev = "%s", subdir = "pk/p_plain" }\np_twin = { git = "%s", rev = "%s", subdir = "pk/P_Plain" }\n' \
    "$NATREPO" "$NATREV3" "$NATREPO" "$NATREV3"
}
nat_twin_app > "$W/nat_twin_pure/pion.toml"
nat_twin pure 'differ only in case'
# A native package joins a sparse checkout that a pure one made: the rest of the commit is added.
nat_app n_walk
cp -R "$W/cache_p_plain" "$W/cache_joined"
OUT=$(PION_CACHE_DIR="$W/cache_joined" "$PIONC" run "$W/nat_n_walk")
[ "$OUT" = 1 ] || fail "n_walk next to a pure package expected 1, got: $OUT"
python3 "$W/nat_same.py" "$W/nat_whole" "$W/cache_joined/git/sparse/$NATREV" pk/n_walk pk/p_plain || fail "joined checkout differs from the whole one"

# `fetch --json` says which package, file and line made it take the whole commit.
ROOTREPO="$W/why_mono"
mkdir -p "$ROOTREPO/src" "$ROOTREPO/pk/w_root/src"
printf '[package]\nname = "rootp"\nversion = "0.1.0"\n' > "$ROOTREPO/pion.toml"
printf 'pub fn r() -> Int { 1 }\n' > "$ROOTREPO/src/lib.pion"
printf '[package]\nname = "w_root"\nversion = "0.1.0"\n[dependencies]\n# "../.."\nrootp = { path = "../.." }\n' > "$ROOTREPO/pk/w_root/pion.toml"
printf 'pub fn pkg_val() -> Int { 1 }\n' > "$ROOTREPO/pk/w_root/src/lib.pion"
$G -C "$ROOTREPO" init -q
$G -C "$ROOTREPO" add .
$G -C "$ROOTREPO" commit -q -m root1
ROOTREV=$(git -C "$ROOTREPO" rev-parse HEAD)
(NATREPO="$ROOTREPO"; nat_app w_root "$ROOTREV")
PION_CACHE_DIR="$W/cache_w_root" "$PIONC" fetch --json "$W/nat_w_root" > "$W/nat_w_root.out" || fail "w_root: $(cat "$W/nat_w_root.out")"
cp "$W/nat.json" "$W/nat_odd.out"
cat > "$W/why.py" <<'PY'
import json, sys
for path in sys.argv[1:]:
    j = json.load(open(path))
    for g in j["git"]:
        assert ("full_checkout" in g) == ("/checkouts/" in g.get("dir", "").replace("\\", "/")), (path, g)
        w = g.get("full_checkout")
        if w:
            print(g["name"], w.get("package", "-"), w.get("file", "-"), w.get("line", "-"), w["form"], sep="|")
PY
set --
for NAT in $NAT_FIELDS p_plain p_libs p_link odd w_link_dir w_link_pion w_link_pure w_root; do set -- "$@" "$W/nat_$NAT.out"; done
python3 "$W/why.py" "$@" | tr -d '\r' > "$W/why.out" || fail "fetch --json full_checkout: bad output"
cat > "$W/why.want" <<'WHY'
n_macro|-|pk/odd.pion|-|directory named like a Pion file, next to native code
w_link_dir|-|pk/w_link_dir/n/dir|-|symlink to `../../shared`
w_link_pion|-|pk/w_link_pion/n/lib.pion|-|symlink to `../../onlypion/src/lib.pion`
w_link_pure|-|pk/w_link_pure/n/flag.h|-|symlink to `../../shared/flag.h`
w_root|pk/w_root|pk/w_root/pion.toml|6|path dependency `rootp` on the repository root
WHY
diff "$W/why.want" "$W/why.out" || fail "fetch --json gives another reason for a full checkout"

# The reason is only a message: without a readable one it is unknown, and `fetch` works as before.
WHY_FILE="$W/cache_w_root/git/checkouts/$ROOTREV.why"
[ -f "$WHY_FILE" ] || fail "no reason file next to checkouts/<rev>"
cp "$WHY_FILE" "$W/why.good"
# Without --json: one line on stderr.
PION_CACHE_DIR="$W/cache_w_root" "$PIONC" fetch --locked --offline "$W/nat_w_root" 2> "$W/why.err" > /dev/null || fail "plain fetch failed"
[ "$(grep -c 'note: whole commit' "$W/why.err")" = 1 ] || fail "plain fetch: $(cat "$W/why.err")"
grep -Fq "pk/w_root/pion.toml:6:" "$W/why.err" || fail "plain fetch names no line: $(cat "$W/why.err")"
for bad in missing empty cut garbage directory; do
  rm -rf "$WHY_FILE"
  case "$bad" in
    missing) ;;
    empty) : > "$WHY_FILE" ;;
    cut) head -n 5 "$W/why.good" > "$WHY_FILE" ;;
    garbage) printf '\000\377\n\n\nx' > "$WHY_FILE" ;;
    directory) mkdir "$WHY_FILE" ;;
  esac
  PION_CACHE_DIR="$W/cache_w_root" "$PIONC" fetch --json --locked --offline "$W/nat_w_root" > "$W/bad.json" || fail "fetch fails on a $bad reason file"
  [ "$(python3 -S "$W/why.py" "$W/bad.json" | tr -d '\r')" = "w_root|-|-|-|unknown" ] || fail "$bad reason file: $(cat "$W/bad.json")"
done
# One that cannot be written does not stop the checkout either.
mkdir -p "$W/cache_why_ro/git/checkouts/$ROOTREV.why/x"
PION_CACHE_DIR="$W/cache_why_ro" "$PIONC" fetch --json "$W/nat_w_root" > "$W/bad.json" || fail "fetch fails when it cannot write the reason"
[ "$(python3 -S "$W/why.py" "$W/bad.json" | tr -d '\r')" = "w_root|-|-|-|unknown" ] || fail "unwritable reason file: $(cat "$W/bad.json")"
# `cache prune` takes the reason with its checkout, and one left without a checkout.
C_WHY="$W/cache_w_link_pure/git/checkouts"
[ -f "$C_WHY/$NATREV.why" ] || fail "no reason file for w_link_pure"
cp "$W/why.good" "$C_WHY/0123456789012345678901234567890123456789.why"
PION_CACHE_DIR="$W/cache_w_link_pure" PION_GIT_PRUNE_GRACE_MS=0 "$PIONC" cache prune --git-max-mb 0 --json > /dev/null
[ ! -e "$C_WHY/$NATREV" ] || fail "cache prune kept checkouts/<rev>"
[ ! -e "$C_WHY/$NATREV.why" ] || fail "cache prune kept the reason of a removed checkout"
[ ! -e "$C_WHY/0123456789012345678901234567890123456789.why" ] || fail "cache prune kept a reason without a checkout"

# A sparse checkout made under older rules (its seal has only `sub:` lines) is planned again.
older() { # older <cache> <pkg>: turn sparse/<rev>.ro into what an older compiler wrote
  printf 'sub:pk/%s\n' "$2" > "$1/git/sparse/$NATREV.ro"
}
if [ -n "$NAT_ASM" ]; then
  # The package's own directory, without the file its `.incbin` reads.
  C_OLD="$W/cache_older_incbin"
  mkdir -p "$C_OLD/git/sparse/$NATREV/pk"
  cp -R "$W/cache_n_incbin/git/repos-v2" "$C_OLD/git/"
  cp -R "$NATREPO/pk/n_incbin" "$C_OLD/git/sparse/$NATREV/pk/"
  older "$C_OLD" n_incbin
  OUT=$(PION_CACHE_DIR="$C_OLD" "$PIONC" run --locked --offline "$W/nat_n_incbin") || fail "older sparse checkout without its .incbin file still does not build"
  [ "$OUT" = 7 ] || fail "older sparse checkout expected 7, got: $OUT"
fi
C_OLD="$W/cache_n_macro_old"
nat_app n_macro
PION_CACHE_DIR="$C_OLD" "$PIONC" fetch "$W/nat_n_macro" > /dev/null || fail "n_macro: fetch failed"
SP_OLD="$C_OLD/git/sparse/$NATREV"
grep -qx 'scan[0-9]*:pk/n_macro' "$SP_OLD.ro" || fail "seal names no rules version: $(cat "$SP_OLD.ro")"
cp "$SP_OLD.ro" "$W/seal.new"
# A file the new rules add is merged in; after that no git command runs.
older "$C_OLD" n_macro
rm -f "$SP_OLD/pk/shared/flag.h"
PION_CACHE_DIR="$C_OLD" "$PIONC" fetch --locked --offline "$W/nat_n_macro" > /dev/null || fail "older sparse checkout is not planned again"
python3 "$W/nat_same.py" "$W/nat_whole" "$SP_OLD" pk/n_macro || fail "planning again did not add the missing file"
cmp "$SP_OLD.ro" "$W/seal.new" || fail "planning again left the older seal"
mkdir -p "$W/no_git"
printf '#!/bin/sh\necho "$*" >> "%s"\nexit 1\n' "$W/no_git.log" > "$W/no_git/git"
chmod +x "$W/no_git/git"
: > "$W/no_git.log"
PATH="$W/no_git:$PATH" PION_CACHE_DIR="$C_OLD" "$PIONC" fetch --locked "$W/nat_n_macro" > /dev/null || fail "warm fetch failed"
[ ! -s "$W/no_git.log" ] || fail "a current seal still ran git: $(cat "$W/no_git.log")"
# What cannot be planned again is used as it is: no mirror offline, no mirror and no remote, git failing.
older "$C_OLD" n_macro
cp "$SP_OLD.ro" "$W/seal.old"
PATH="$W/no_git:$PATH" PION_CACHE_DIR="$C_OLD" "$PIONC" fetch --locked "$W/nat_n_macro" > /dev/null || fail "older sparse checkout unusable when git fails"
mv "$C_OLD/git/repos-v2" "$W/older_mirrors"
OUT=$(PION_CACHE_DIR="$C_OLD" "$PIONC" run --locked --offline "$W/nat_n_macro" -- --json 2> "$W/older.err") || fail "older sparse checkout unusable offline without a mirror"
[ "$(grep -c "note: commit $(printf %.12s "$NATREV") of .*PION_GIT_REPLAN_RETRY_MS=0" "$W/older.err")" = 1 ] || fail "expected one note about the older checkout: $(cat "$W/older.err")"
PION_CACHE_DIR="$C_OLD" "$PIONC" fetch --json --locked --offline "$W/nat_n_macro" 2> "$W/older.err" > /dev/null || fail "older sparse checkout unusable under --json"
[ ! -s "$W/older.err" ] || fail "--json wrote to stderr: $(cat "$W/older.err")"
[ "$OUT" = 1 ] || fail "older sparse checkout offline expected 1, got: $OUT"
mv "$NATREPO" "$NATREPO.away"
OUT=$(PION_CACHE_DIR="$C_OLD" "$PIONC" run --locked "$W/nat_n_macro") || fail "older sparse checkout unusable without its remote"
[ "$OUT" = 1 ] || fail "older sparse checkout without its remote expected 1, got: $OUT"
cmp "$SP_OLD.ro" "$W/seal.old" || fail "a checkout that was not planned again got a new seal"
# A remote that failed is not asked again on every build, only after a while.
: > "$W/no_git.log"
PATH="$W/no_git:$PATH" PION_CACHE_DIR="$C_OLD" "$PIONC" fetch --locked "$W/nat_n_macro" > /dev/null || fail "older sparse checkout unusable after its remote failed"
[ ! -s "$W/no_git.log" ] || fail "a remote that just failed was asked again: $(cat "$W/no_git.log")"
PATH="$W/no_git:$PATH" PION_GIT_REPLAN_RETRY_MS=0 PION_CACHE_DIR="$C_OLD" "$PIONC" fetch --locked "$W/nat_n_macro" > /dev/null || fail "older sparse checkout unusable when its remote is asked again"
[ "$(grep -c 'ls-remote' "$W/no_git.log")" = 1 ] || fail "expected one question to the remote: $(cat "$W/no_git.log")"
! grep -q ' fetch ' "$W/no_git.log" || fail "fetched from a remote that does not answer: $(cat "$W/no_git.log")"
mv "$NATREPO.away" "$NATREPO"
PION_GIT_REPLAN_RETRY_MS=0 PION_CACHE_DIR="$C_OLD" "$PIONC" fetch --locked "$W/nat_n_macro" > /dev/null || fail "older sparse checkout is not planned again once its remote is back"
PION_CACHE_DIR="$C_OLD" "$PIONC" fetch --locked "$W/nat_n_macro" 2> "$W/older.err" > /dev/null || fail "fetch after planning again failed"
cmp "$SP_OLD.ro" "$W/seal.new" || fail "the remote is back, the older seal stayed"
[ ! -s "$W/older.err" ] || fail "a note about a checkout that is no longer older: $(cat "$W/older.err")"

# A C object made while a header was missing is not used once it is there: `__has_include` leaves no trace of a miss.
# The second git cache has the name of one of its own directories.
printf 'import "n_walk"\ntest "probe" { assert(n_walk::pkg_val() == 1, "made without the header") }\n' > "$W/nat_n_walk/src/main_test.pion"
for GIT_DIR_NAME in git sparse; do
  C_OLD="$W/cache_older_probe_$GIT_DIR_NAME"
  SP_OLD="$C_OLD/$GIT_DIR_NAME/sparse/$NATREV"
  mkdir -p "$C_OLD"
  cp -R "$W/cache_n_walk/git" "$C_OLD/$GIT_DIR_NAME"
  rm -f "$SP_OLD/pk/shared/flag.h"
  printf 'sub:pk/n_walk\n' > "$SP_OLD.ro"
  mv "$C_OLD/$GIT_DIR_NAME/repos-v2" "$W/probe_mirrors"
  OUT=$(PION_CACHE_DIR="$C_OLD" PION_GIT_CACHE_DIR="$C_OLD/$GIT_DIR_NAME" "$PIONC" run --locked --offline "$W/nat_n_walk") || fail "older checkout without a header does not build"
  [ "$OUT" = 0 ] || fail "older checkout without the header expected 0, got: $OUT"
  ! PION_CACHE_DIR="$C_OLD" PION_GIT_CACHE_DIR="$C_OLD/$GIT_DIR_NAME" "$PIONC" test --locked --offline "$W/nat_n_walk" > "$W/probe.out" 2>&1 || fail "the test passes without the header"
  grep -q 'made without the header' "$W/probe.out" || fail "the test fails for another reason: $(cat "$W/probe.out")"
  [ -n "$(ls "$C_OLD/obj" | grep '^cstub_dep_')" ] || fail "the object made without the header was not cached: this tests nothing"
  rm -rf "$C_OLD/$GIT_DIR_NAME/repos-v2" # holds a lock file by now
  mv "$W/probe_mirrors" "$C_OLD/$GIT_DIR_NAME/repos-v2"
  OUT=$(PION_CACHE_DIR="$C_OLD" PION_GIT_CACHE_DIR="$C_OLD/$GIT_DIR_NAME" "$PIONC" run --locked --offline "$W/nat_n_walk") || fail "build after the header was added failed"
  [ "$OUT" = 1 ] || fail "the header is there, the program still has the object made without it: $OUT"
  PION_CACHE_DIR="$C_OLD" PION_GIT_CACHE_DIR="$C_OLD/$GIT_DIR_NAME" "$PIONC" test --locked --offline "$W/nat_n_walk" > "$W/probe.out" 2>&1 || fail "the header is there, the test still has the object made without it: $(cat "$W/probe.out")"
  python3 "$W/nat_same.py" "$W/nat_whole" "$SP_OLD" pk/n_walk || fail "n_walk: the header was not added"
done

# A remote that answers the question and then fails to send the commit: without an answer its host is
# left alone, after any other failure only that URL.
mkdir -p "$W/git_sends"
cat > "$W/git_sends/git" <<EOF
#!/bin/sh
case " \$* " in
  *" ls-remote "*) echo ls-remote >> "$W/git_sends.log"; exit 0 ;;
  *" fetch "*) echo fetch >> "$W/git_sends.log"; echo "fatal: unable to access: \$SENDS_ERR" >&2; exit 128 ;;
esac
exec "$(command -v git)" "\$@"
EOF
chmod +x "$W/git_sends/git"
cp -R "$W/nat_n_macro" "$W/nat_sends"
for f in pion.toml pion.lock; do
  sed "s|$NATREPO|https://git.invalid/a/b.git|" "$W/nat_n_macro/$f" > "$W/nat_sends/$f"
done
put_off() { # put_off <git's error> <what is left alone>
  C_OLD="$W/cache_sends"
  rm -rf "$C_OLD"
  mkdir -p "$C_OLD"
  cp -R "$W/cache_n_macro_old/git" "$C_OLD/"
  rm -rf "$C_OLD/git/repos-v2" "$C_OLD/git/replan"
  older "$C_OLD" n_macro
  : > "$W/git_sends.log"
  for _ in 1 2; do
    SENDS_ERR="$1" PION_GIT_RETRY_BACKOFF_MS=0 PATH="$W/git_sends:$PATH" PION_CACHE_DIR="$C_OLD" "$PIONC" fetch --locked "$W/nat_sends" > /dev/null || fail "older checkout unusable after: $1"
  done
  grep -q fetch "$W/git_sends.log" || fail "nothing was fetched: this tests nothing"
  [ "$(grep -c ls-remote "$W/git_sends.log")" = 1 ] || fail "asked again after: $1"
  WANT=$(python3 -S -c 'import hashlib, sys; print(hashlib.sha256(sys.argv[1].encode()).hexdigest())' "$2")
  [ "$(ls "$C_OLD/git/replan")" = "$WANT" ] || fail "expected only $2 to be left alone after: $1"
}
put_off "Operation too slow. Less than 1000 bytes/sec transferred the last 30 seconds" https://git.invalid
put_off "The requested URL returned error: 404" https://git.invalid/a/b.git
put_off "Authentication failed" https://git.invalid/a/b.git

# In one command an older package is used as it is and another one is added to the same checkout:
# only the added one gets the current rules in the seal.
C_OLD="$W/cache_older_two"
SP_OLD="$C_OLD/git/sparse/$NATREV"
mkdir -p "$C_OLD" "$W/nat_two/src" "$W/git_two"
cp -R "$W/cache_n_macro_old/git" "$C_OLD/"
older "$C_OLD" n_macro
{
  sed '/^\[native\]/,$d' "$W/nat_n_macro/pion.toml"
  printf 'p_plain = { git = "%s", rev = "%s", subdir = "pk/p_plain" }\n[native]\nallow_deps = ["n_macro"]\n' "$NATREPO" "$NATREV"
} > "$W/nat_two/pion.toml"
cp "$W/nat_n_macro/src/main.pion" "$W/nat_two/src/"
# Git that cannot check out all of a commit, with or without its Pion files.
printf '#!/bin/sh\ncase " $* " in *" -- . "*) echo refused >> "%s"; exit 1 ;; esac\nexec "%s" "$@"\n' "$W/git_two.log" "$(command -v git)" > "$W/git_two/git"
chmod +x "$W/git_two/git"
PATH="$W/git_two:$PATH" PION_CACHE_DIR="$C_OLD" "$PIONC" fetch "$W/nat_two" 2> "$W/older.err" > /dev/null || fail "older package next to an added one: $(cat "$W/older.err")"
[ -s "$W/git_two.log" ] || fail "the older package was not planned again: this tests nothing"
[ "$(grep -c '^note: commit' "$W/older.err")" = 1 ] || fail "expected one note for the older package: $(cat "$W/older.err")"
grep -qx 'scan[0-9]*:pk/p_plain' "$SP_OLD.ro" || fail "the added package has no rules version: $(cat "$SP_OLD.ro")"
grep -qx 'sub:pk/n_macro' "$SP_OLD.ro" || fail "the older package left the seal: $(cat "$SP_OLD.ro")"
! grep -q 'scan[0-9]*:pk/n_macro' "$SP_OLD.ro" || fail "the older package was sealed as current: $(cat "$SP_OLD.ro")"

# 3c. Dual-package shared header resolving distinct -I cfg.h -> distinct external headers with ancestor .gitattributes
DUALREPO="$W/dual_mono"
mkdir -p "$DUALREPO/packages/shared" "$DUALREPO/packages/ext1" "$DUALREPO/packages/ext2" \
  "$DUALREPO/packages/unused/src" \
  "$DUALREPO/packages/d1/src" "$DUALREPO/packages/d1/native" "$DUALREPO/packages/d1/inc1" \
  "$DUALREPO/packages/d2/src" "$DUALREPO/packages/d2/native" "$DUALREPO/packages/d2/inc2"
printf '[package]\nname = "unused"\nversion = "0.1.0"\n' > "$DUALREPO/packages/unused/pion.toml"
printf 'pub fn u() -> Int { 0 }\n' > "$DUALREPO/packages/unused/src/lib.pion"
cat > "$DUALREPO/packages/shared/common.h" <<'H'
#pragma once
#include <stdint.h>
#include <cfg.h>
static inline int64_t dual_val(int64_t x) { return x + EXT_VAL; }
H
printf '*.h text eol=crlf\n' > "$DUALREPO/packages/ext1/.gitattributes"
printf '#pragma once\n#define EXT_VAL 100\n' > "$DUALREPO/packages/ext1/e1.h"
printf '*.h text eol=crlf\n' > "$DUALREPO/packages/ext2/.gitattributes"
printf '#pragma once\n#define EXT_VAL 200\n' > "$DUALREPO/packages/ext2/e2.h"
cat > "$DUALREPO/packages/d1/pion.toml" <<'TOML'
[package]
name = "d1"
version = "0.1.0"

[link]
c_sources = ["native/d1.c"]
cc_flags = ["-Iinc1"]
TOML
printf '#pragma once\n#include "../../ext1/e1.h"\n' > "$DUALREPO/packages/d1/inc1/cfg.h"
printf '#include "../../shared/common.h"\nint64_t d1_c(int64_t x) { return dual_val(x); }\n' > "$DUALREPO/packages/d1/native/d1.c"
printf 'extern "C" fn d1_c(x : Int) -> Int\npub fn pkg_val() -> Int { unsafe { d1_c(1) } }\n' > "$DUALREPO/packages/d1/src/lib.pion"
cat > "$DUALREPO/packages/d2/pion.toml" <<'TOML'
[package]
name = "d2"
version = "0.1.0"

[link]
c_sources = ["native/d2.c"]
cc_flags = ["-Iinc2"]
TOML
printf '#pragma once\n#include "../../ext2/e2.h"\n' > "$DUALREPO/packages/d2/inc2/cfg.h"
printf '#include "../../shared/common.h"\nint64_t d2_c(int64_t x) { return dual_val(x); }\n' > "$DUALREPO/packages/d2/native/d2.c"
printf 'extern "C" fn d2_c(x : Int) -> Int\npub fn pkg_val() -> Int { unsafe { d2_c(2) } }\n' > "$DUALREPO/packages/d2/src/lib.pion"

$G -C "$DUALREPO" init -q
$G -C "$DUALREPO" add .
$G -C "$DUALREPO" commit -q -m "dual1"
DUALREV=$(git -C "$DUALREPO" rev-parse HEAD)

C_DUAL="$W/cache_dual"
mkdir -p "$W/app_d1/src" "$W/app_d2/src"
cat > "$W/app_d1/pion.toml" <<TOML
[package]
name = "app_d1"
version = "0.1.0"

[dependencies]
d1 = { git = "$DUALREPO", rev = "$DUALREV", subdir = "packages/d1" }

[native]
allow_deps = ["d1"]
TOML
printf 'import "d1"\npub fn main(world : World) -> Int {\n  io_println(world, d1::pkg_val().to_string())\n  0\n}\n' > "$W/app_d1/src/main.pion"
OUT=$(PION_CACHE_DIR="$C_DUAL" "$PIONC" run "$W/app_d1")
[ "$OUT" = "101" ] || fail "dual d1 expected 101, got: $OUT"
SPDUAL="$C_DUAL/git/sparse/$DUALREV"
[ ! -e "$C_DUAL/git/checkouts/$DUALREV" ] || fail "dual d1 must stay sparse"
[ -f "$SPDUAL/packages/ext1/.gitattributes" ] || fail "dual d1 missing ext1/.gitattributes"
python3 -c 'import sys; b=open(sys.argv[1],"rb").read(); assert b==b"#pragma once\r\n#define EXT_VAL 100\r\n", repr(b)' "$SPDUAL/packages/ext1/e1.h" \
  || fail "dual d1 ignored ext1/.gitattributes eol=crlf"
DUAL_META_BEFORE=$(python3 -S -c 'import hashlib,os,stat,sys
for p in sys.argv[1:]:
  st=os.stat(p)
  print(p, st.st_ino, stat.S_IMODE(st.st_mode), hashlib.sha256(open(p,"rb").read()).hexdigest())
' "$SPDUAL/packages/shared/common.h" "$SPDUAL/packages/ext1/e1.h")

cat > "$W/app_d2/pion.toml" <<TOML
[package]
name = "app_d2"
version = "0.1.0"

[dependencies]
d2 = { git = "$DUALREPO", rev = "$DUALREV", subdir = "packages/d2" }

[native]
allow_deps = ["d2"]
TOML
cat > "$W/app_d2/pion.lock" <<TOML
version = 1

[[package]]
name = "d2"
git = "$DUALREPO"
ref = "rev:$DUALREV"
rev = "$DUALREV"
subdir = "packages/d2"
TOML
printf 'import "d2"\npub fn main(world : World) -> Int {\n  io_println(world, d2::pkg_val().to_string())\n  0\n}\n' > "$W/app_d2/src/main.pion"
OUT=$(PION_CACHE_DIR="$C_DUAL" "$PIONC" run --locked --offline "$W/app_d2")
[ "$OUT" = "202" ] || fail "dual d2 expected 202, got: $OUT"
[ ! -e "$C_DUAL/git/checkouts/$DUALREV" ] || fail "dual d2 merge promoted to full checkout"
[ -f "$SPDUAL/packages/ext2/.gitattributes" ] || fail "dual d2 missing ext2/.gitattributes"
python3 -c 'import sys; b=open(sys.argv[1],"rb").read(); assert b==b"#pragma once\r\n#define EXT_VAL 200\r\n", repr(b)' "$SPDUAL/packages/ext2/e2.h" \
  || fail "dual d2 ignored ext2/.gitattributes eol=crlf"
DUAL_META_AFTER=$(python3 -S -c 'import hashlib,os,stat,sys
for p in sys.argv[1:]:
  st=os.stat(p)
  assert (st.st_mode & 0o222) == 0, f"expected read-only mode on {p}, got {oct(st.st_mode)}"
  print(p, st.st_ino, stat.S_IMODE(st.st_mode), hashlib.sha256(open(p,"rb").read()).hexdigest())
' "$SPDUAL/packages/shared/common.h" "$SPDUAL/packages/ext1/e1.h")
[ "$DUAL_META_BEFORE" = "$DUAL_META_AFTER" ] || fail "dual merge disturbed sealed headers: before=[$DUAL_META_BEFORE] after=[$DUAL_META_AFTER]"
python3 -c 'import os,sys; st=os.stat(sys.argv[1]); assert (st.st_mode & 0o222) == 0, oct(st.st_mode)' "$SPDUAL/packages/ext2/e2.h" \
  || fail "dual d2 ext2/e2.h not read-only"
[ ! -e "$SPDUAL/packages/unused/pion.toml" ] || fail "dual sparse checkout leaked packages/unused"
grep -qx 'sub:packages/d1' "$SPDUAL.ro" || fail "dual merge dropped sub:packages/d1"
grep -qx 'sub:packages/d2' "$SPDUAL.ro" || fail "dual merge missing sub:packages/d2"

# Same-plan fresh-cache regression: one `pionc run` simultaneously locking both d1 and d2
C_DUAL12="$W/cache_dual12"
mkdir -p "$W/app_d12/src"
cat > "$W/app_d12/pion.toml" <<TOML
[package]
name = "app_d12"
version = "0.1.0"

[dependencies]
d1 = { git = "$DUALREPO", rev = "$DUALREV", subdir = "packages/d1" }
d2 = { git = "$DUALREPO", rev = "$DUALREV", subdir = "packages/d2" }

[native]
allow_deps = ["d1", "d2"]
TOML
cat > "$W/app_d12/pion.lock" <<TOML
version = 1

[[package]]
name = "d1"
git = "$DUALREPO"
ref = "rev:$DUALREV"
rev = "$DUALREV"
subdir = "packages/d1"

[[package]]
name = "d2"
git = "$DUALREPO"
ref = "rev:$DUALREV"
rev = "$DUALREV"
subdir = "packages/d2"
TOML
cat > "$W/app_d12/src/main.pion" <<'PION'
import "d1"
import "d2"
pub fn main(world : World) -> Int {
  io_println(world, (d1::pkg_val() + d2::pkg_val()).to_string())
  0
}
PION
OUT=$(PION_CACHE_DIR="$C_DUAL12" "$PIONC" run --locked "$W/app_d12")
[ "$OUT" = "303" ] || fail "dual same-plan d1+d2 expected 303, got: $OUT"
SPDUAL12="$C_DUAL12/git/sparse/$DUALREV"
[ ! -e "$C_DUAL12/git/checkouts/$DUALREV" ] || fail "dual same-plan d1+d2 must stay sparse"
[ -f "$SPDUAL12/packages/ext1/e1.h" ] || fail "dual same-plan missing ext1/e1.h"
[ -f "$SPDUAL12/packages/ext2/e2.h" ] || fail "dual same-plan missing ext2/e2.h"
[ ! -e "$SPDUAL12/packages/unused/pion.toml" ] || fail "dual same-plan leaked packages/unused"
grep -qx 'sub:packages/d1' "$SPDUAL12.ro" || fail "dual same-plan missing sub:packages/d1"
grep -qx 'sub:packages/d2' "$SPDUAL12.ro" || fail "dual same-plan missing sub:packages/d2"

# 4. Symlink inside packages/sympkg falls back safely to full checkouts/<rev> so relative symlink target resolves!
mkdir -p "$W/sp_sym/src"
cat > "$W/sp_sym/pion.toml" <<TOML
[package]
name = "sp_sym"
version = "0.1.0"

[dependencies]
sympkg = { git = "$MREPO", tag = "a-v0.1.0", subdir = "packages/sympkg" }
TOML
cat > "$W/sp_sym/src/main.pion" <<'PION'
import "sympkg"
pub fn main(world : World) -> Int {
  io_println(world, sympkg::base_val().to_string())
  0
}
PION
C_SYM="$W/cache_sym"
OUT=$(PION_CACHE_DIR="$C_SYM" "$PIONC" run "$W/sp_sym")
[ "$OUT" = "10" ] || fail "symlink fallback app expected 10, got: $OUT"
grep -qx '1' "$C_SYM/git/checkouts/$REV1.ro" || fail "expected full seal '1' after symlink fallback"
[ -f "$C_SYM/git/checkouts/$REV1/packages/unused/pion.toml" ] || fail "expected full checkout after symlink fallback"
cmp -s "$SP1/packages/a/sample.data" "$C_SYM/git/checkouts/$REV1/packages/a/sample.data" \
  || fail "sparse vs full checkout sample.data bytes differed under .gitattributes"

# 5. Sparse -> full coexistence when a second workspace depends on repo root (subdir = "") at the same rev!
mkdir -p "$W/up_sub_app/src" "$W/up_root_app/src"
cat > "$W/up_sub_app/pion.toml" <<TOML
[package]
name = "up_sub_app"
version = "0.1.0"

[dependencies]
upsub = { git = "$UPREPO", branch = "main", subdir = "sub" }
TOML
cat > "$W/up_sub_app/src/main.pion" <<'PION'
import "upsub"
pub fn main(world : World) -> Int {
  io_println(world, upsub::upsub_val().to_string())
  0
}
PION
OUT=$(PION_CACHE_DIR="$C_SP" "$PIONC" run "$W/up_sub_app")
[ "$OUT" = "44" ] || fail "up_sub_app expected 44, got: $OUT"
SPUP="$C_SP/git/sparse/$UPREV"
FULLUP="$C_SP/git/checkouts/$UPREV"
[ ! -e "$FULLUP" ] || fail "up_sub_app should use sparse/<rev>, not checkouts/<rev>"
[ ! -e "$SPUP/other" ] || fail "up_sub_app sparse checkout leaked other/"
grep -qx 'sub:sub' "$SPUP.ro" || fail "expected sub:sub in $SPUP.ro"

cat > "$W/up_root_app/pion.toml" <<TOML
[package]
name = "up_root_app"
version = "0.1.0"

[dependencies]
uproot = { git = "$UPREPO", branch = "main" }
TOML
cat > "$W/up_root_app/src/main.pion" <<'PION'
import "uproot"
pub fn main(world : World) -> Int {
  io_println(world, uproot::uproot_val().to_string())
  0
}
PION
OUT=$(PION_CACHE_DIR="$C_SP" "$PIONC" run "$W/up_root_app")
[ "$OUT" = "55" ] || fail "up_root_app expected 55, got: $OUT"
[ -f "$FULLUP/other/pion.toml" ] || fail "full checkout missing other/"
[ -f "$FULLUP/sub/pion.toml" ] || fail "full checkout missing sub/"
grep -qx '1' "$FULLUP.ro" || fail "expected full seal '1' in checkouts/<rev>.ro"

# A missing root manifest must be restored in the full tree, even offline.
rm -f "$FULLUP/pion.toml"
OUT=$(PION_CACHE_DIR="$C_SP" "$PIONC" run --locked --offline "$W/up_root_app")
[ "$OUT" = 55 ] && [ -f "$FULLUP/pion.toml" ] || fail "missing root manifest after repair"

# 6. Batched --depth=1 fetch for 2 locked commits (REV1 + REV2) from the same URL + fallback when remote rejects --depth=1!
mkdir -p "$W/batch_app/src"
cat > "$W/batch_app/pion.toml" <<TOML
[package]
name = "batch_app"
version = "0.1.0"

[dependencies]
a = { git = "$MREPO", tag = "a-v0.1.0", subdir = "packages/a" }
b = { git = "$MREPO", tag = "b-v0.2.0", subdir = "packages/b" }
TOML
cat > "$W/batch_app/pion.lock" <<TOML
version = 1

[[package]]
name = "a"
git = "$MREPO"
ref = "tag:a-v0.1.0"
rev = "$REV1"
subdir = "packages/a"

[[package]]
name = "b"
git = "$MREPO"
ref = "tag:b-v0.2.0"
rev = "$REV2"
subdir = "packages/b"
TOML
cat > "$W/batch_app/src/main.pion" <<'PION'
import "a"
import "b"
pub fn main(world : World) -> Int {
  io_println(world, (a::a_val() + b::b_val()).to_string())
  0
}
PION
MBAR="$W/batch_bar"
mkdir -p "$MBAR/bin"
cat > "$MBAR/bin/git" <<WRAP
#!/bin/sh
case " \$* " in
  *" fetch "*) echo "\$*" >> "$MBAR/fetches.log" ;;
esac
exec "$REAL_GIT" "\$@"
WRAP
chmod +x "$MBAR/bin/git"
C_BATCH="$W/cache_batch"
# Two restored seals but neither locked manifest. Both revisions still
# belong in one fetch, even if the second one also has a stale sparse seal.
mkdir -p "$C_BATCH/git/sparse/$REV2" "$C_BATCH/git/checkouts/$REV2"
printf '1\n' > "$C_BATCH/git/checkouts/$REV2.ro"
printf 'sub:packages/b\n' > "$C_BATCH/git/sparse/$REV2.ro"
OUT=$(PATH="$MBAR/bin:$PATH" PION_CACHE_DIR="$C_BATCH" "$PIONC" run --locked "$W/batch_app")
[ "$OUT" = "46" ] || fail "batch_app expected 46, got: $OUT"
N_BFETCH=$(wc -l < "$MBAR/fetches.log" | tr -d ' ')
[ "$N_BFETCH" = "1" ] || fail "expected 1 batched shallow fetch for REV1+REV2, got $N_BFETCH: $(cat "$MBAR/fetches.log")"
grep -q -- "--depth=1" "$MBAR/fetches.log" || fail "batched fetch missing --depth=1: $(cat "$MBAR/fetches.log")"
grep -q "$REV1" "$MBAR/fetches.log" || fail "batched fetch missing REV1"
grep -q "$REV2" "$MBAR/fetches.log" || fail "batched fetch missing REV2"
[ ! -e "$C_BATCH/git/checkouts/$REV1" ] || fail "batch_app REV1 should use sparse/<rev>"
[ ! -e "$C_BATCH/git/sparse/$REV1/packages/unused" ] || fail "batch_app REV1 leaked packages/unused"
[ ! -e "$C_BATCH/git/sparse/$REV2/packages/unused" ] || fail "batch_app REV2 leaked packages/unused"
# Simulate a legacy remote rejecting --depth=1 OID fetch: must fall back cleanly to full fetch!
FBAR2="$W/fallback_bar"
mkdir -p "$FBAR2/bin"
cat > "$FBAR2/bin/git" <<WRAP
#!/bin/sh
case " \$* " in
  *" fetch "*" --depth=1 "*)
    echo "reject-shallow" >> "$FBAR2/fetches.log"
    echo "error: Server does not allow request for unadvertised object" >&2
    exit 128 ;;
  *" fetch "*)
    echo "full-fetch" >> "$FBAR2/fetches.log" ;;
esac
exec "$REAL_GIT" "\$@"
WRAP
chmod +x "$FBAR2/bin/git"
C_FB="$W/cache_fallback"
OUT=$(PATH="$FBAR2/bin:$PATH" PION_CACHE_DIR="$C_FB" "$PIONC" run --locked "$W/batch_app")
[ "$OUT" = "46" ] || fail "shallow-reject fallback expected 46, got: $OUT"
grep -qx 'reject-shallow' "$FBAR2/fetches.log" || fail "fallback test never exercised --depth=1 rejection"
grep -qx 'full-fetch' "$FBAR2/fetches.log" || fail "fallback test never fell back to full fetch"
[ ! -e "$C_FB/git/sparse/$REV1/packages/unused" ] || fail "fallback sparse checkout leaked packages/unused"
[ ! -e "$C_FB/git/sparse/$REV2/packages/unused" ] || fail "fallback sparse checkout leaked packages/unused in REV2"
echo "sparse monorepo + .gitattributes + unsealed recovery + native files + symlink fallback + batched shallow -> OK"
) > "$W/group4.log" 2>&1 &
GROUP_PIDS="$GROUP_PIDS $!"

# ==============================================================================
# Group 5: git checkout cache prune (LRU + .used refresh + superseded sparse
#          reclaim + live kernel peer-pin protection + dead-pin/trash/tmp
#          recovery + grace window + read-only --offline + concurrent race)
# ==============================================================================
(
set -eu
PR_REPO="$W/prune_repo"
mkdir -p "$PR_REPO/src" "$PR_REPO/packages/p/src"
cat > "$PR_REPO/pion.toml" <<'TOML'
[package]
name = "proot"
version = "0.1.0"
TOML
cat > "$PR_REPO/src/lib.pion" <<'PION'
pub fn proot_val() -> Int { 100 }
PION
cat > "$PR_REPO/packages/p/pion.toml" <<'TOML'
[package]
name = "p"
version = "0.1.0"
TOML
python3 -S - "$PR_REPO/packages/p/blob.dat" <<'PY'
import sys
open(sys.argv[1], "wb").write(b"X" * 32768)
PY
cat > "$PR_REPO/packages/p/src/lib.pion" <<'PION'
pub fn p_val() -> Int { 10 }
PION
git -C "$PR_REPO" init -q -b main
git -C "$PR_REPO" config user.email "ci@example.com"
git -C "$PR_REPO" config user.name "ci"
git -C "$PR_REPO" add .
git -C "$PR_REPO" commit -q -m "pr1"
PR1=$(git -C "$PR_REPO" rev-parse HEAD)
git -C "$PR_REPO" tag v1

cat > "$PR_REPO/packages/p/src/lib.pion" <<'PION'
pub fn p_val() -> Int { 20 }
PION
git -C "$PR_REPO" commit -q -am "pr2"
PR2=$(git -C "$PR_REPO" rev-parse HEAD)
git -C "$PR_REPO" tag v2

cat > "$PR_REPO/packages/p/src/lib.pion" <<'PION'
pub fn p_val() -> Int { 30 }
PION
git -C "$PR_REPO" commit -q -am "pr3"
PR3=$(git -C "$PR_REPO" rev-parse HEAD)
git -C "$PR_REPO" tag v3

mk_pr_app() {
  d="$W/$1"; tag="$2"; rev="$3"; sub="$4"; pkg="$5"; fnm="$6"
  mkdir -p "$d/src"
  if [ -n "$sub" ]; then
    printf '[package]\nname = "%s"\nversion = "0.1.0"\n\n[dependencies]\n%s = { git = "%s", tag = "%s", subdir = "%s" }\n' "$1" "$pkg" "$PR_REPO" "$tag" "$sub" > "$d/pion.toml"
    printf 'version = 1\n\n[[package]]\nname = "%s"\ngit = "%s"\nref = "tag:%s"\nrev = "%s"\nsubdir = "%s"\n' "$pkg" "$PR_REPO" "$tag" "$rev" "$sub" > "$d/pion.lock"
  else
    printf '[package]\nname = "%s"\nversion = "0.1.0"\n\n[dependencies]\n%s = { git = "%s", tag = "%s" }\n' "$1" "$pkg" "$PR_REPO" "$tag" > "$d/pion.toml"
    printf 'version = 1\n\n[[package]]\nname = "%s"\ngit = "%s"\nref = "tag:%s"\nrev = "%s"\n' "$pkg" "$PR_REPO" "$tag" "$rev" > "$d/pion.lock"
  fi
  printf 'import "%s"\npub fn main(world : World) -> Int {\n  io_println(world, %s::%s().to_string())\n  0\n}\n' "$pkg" "$pkg" "$fnm" > "$d/src/main.pion"
}
mk_pr_app pr_app1 v1 "$PR1" "packages/p" p p_val
mk_pr_app pr_app1_full v1 "$PR1" "" proot proot_val
mk_pr_app pr_app2 v2 "$PR2" "packages/p" p p_val
mk_pr_app pr_app3 v3 "$PR3" "packages/p" p p_val

C_PR="$W/cache_prune"
# 1. Superseded sparse/<rev> reclaim when full checkouts/<rev> exists + stats breakdown
PION_CACHE_DIR="$C_PR" "$PIONC" fetch --locked --json "$W/pr_app1" >/dev/null
PION_CACHE_DIR="$C_PR" "$PIONC" fetch --locked --json "$W/pr_app1_full" >/dev/null
[ -d "$C_PR/git/sparse/$PR1" ] || fail "expected sparse/$PR1 before supersede prune"
[ -d "$C_PR/git/checkouts/$PR1" ] || fail "expected checkouts/$PR1 before supersede prune"
ST_JSON=$(PION_CACHE_DIR="$C_PR" "$PIONC" cache stats --json)
python3 -S - "$ST_JSON" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert d["ok"] is True
assert d["git_checkouts"]["bytes"] > 30000, d
assert d["git_sparse"]["bytes"] > 30000, d
PY
SUP_JSON=$(PION_CACHE_DIR="$C_PR" PION_GIT_PRUNE_GRACE_MS=0 "$PIONC" cache prune --json)
python3 -S - "$SUP_JSON" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert d["ok"] is True and d["git_evicted"] == 1, d
assert d["git_after_bytes"] < d["git_before_bytes"], d
PY
[ ! -e "$C_PR/git/sparse/$PR1" ] || fail "superseded sparse/$PR1 was not reclaimed"
[ -d "$C_PR/git/checkouts/$PR1" ] || fail "full checkouts/$PR1 should remain after supersede prune"
[ -f "$C_PR/git/sparse/$PR1.flock" ] || fail "sparse/$PR1.flock must never be deleted"

# 2. LRU eviction order + .used refresh + .flock inode preservation
C_LRU="$W/cache_lru"
PION_CACHE_DIR="$C_LRU" "$PIONC" fetch --locked --json "$W/pr_app1" >/dev/null
PION_CACHE_DIR="$C_LRU" "$PIONC" fetch --locked --json "$W/pr_app2" >/dev/null
PION_CACHE_DIR="$C_LRU" "$PIONC" fetch --locked --json "$W/pr_app3" >/dev/null
printf '1000\n' > "$C_LRU/git/sparse/$PR1.used"
printf '2000\n' > "$C_LRU/git/sparse/$PR2.used"
printf '3000\n' > "$C_LRU/git/sparse/$PR3.used"
# Refresh PR1 via fetch with PION_GIT_LRU_TOUCH_MS=0 -> PR2 becomes oldest!
PION_CACHE_DIR="$C_LRU" PION_GIT_LRU_TOUCH_MS=0 "$PIONC" fetch --locked --json "$W/pr_app1" >/dev/null
FLOCK_INO_BEFORE=$(python3 -S -c 'import os,sys; print(os.stat(sys.argv[1]).st_ino)' "$C_LRU/git/sparse/$PR2.flock")
LRU_JSON=$(PION_CACHE_DIR="$C_LRU" PION_GIT_CACHE_MAX_KB=75 PION_GIT_PRUNE_GRACE_MS=0 "$PIONC" cache prune --json)
python3 -S - "$LRU_JSON" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert d["ok"] is True and d["git_evicted"] == 1, d
assert d["git_after_bytes"] <= 75 * 1024, d
PY
[ -d "$C_LRU/git/sparse/$PR1" ] || fail "refreshed PR1 should survive LRU prune"
[ ! -e "$C_LRU/git/sparse/$PR2" ] || fail "oldest PR2 should be evicted by LRU prune"
[ -d "$C_LRU/git/sparse/$PR3" ] || fail "newest PR3 should survive LRU prune"
FLOCK_INO_AFTER=$(python3 -S -c 'import os,sys; print(os.stat(sys.argv[1]).st_ino)' "$C_LRU/git/sparse/$PR2.flock")
[ "$FLOCK_INO_BEFORE" = "$FLOCK_INO_AFTER" ] || fail "PR2.flock inode changed during prune!"
ls "$C_LRU/git/repos-v2/"*.git >/dev/null 2>&1 || fail "bare repos-v2 must not be deleted by prune"

# 3. Live kernel peer-pin protection + dead-pin recovery + offline re-materialization
READY_FIFO="$W/peer_ready.fifo"
STOP_FIFO="$W/peer_stop.fifo"
mkfifo "$READY_FIFO" "$STOP_FIFO"
python3 -S - "$C_LRU/git/pins" "$PR3" "$READY_FIFO" "$STOP_FIFO" <<'PY' &
import fcntl, os, sys
pins_dir, rev, ready_fifo, stop_fifo = sys.argv[1:5]
os.makedirs(pins_dir, exist_ok=True)
lp = os.path.join(pins_dir, "90001_1700000000000_1.pin.lock")
dp = os.path.join(pins_dir, "90001_1700000000000_1.pin")
fd = os.open(lp, os.O_CREAT | os.O_RDWR, 0o644)
fcntl.flock(fd, fcntl.LOCK_EX)
with open(dp, "w") as f:
    f.write(rev + "\n")
with open(ready_fifo, "w") as rf:
    rf.write("ready\n")
with open(stop_fifo, "r") as sf:
    sf.read()
os.close(fd)
PY
PEER_PID=$!
read -r _ < "$READY_FIFO"
PIN_JSON=$(PION_CACHE_DIR="$C_LRU" PION_GIT_PRUNE_GRACE_MS=0 "$PIONC" cache prune --git-max-mb 0 --json)
python3 -S - "$PIN_JSON" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert d["ok"] is True and d["git_evicted"] == 1 and d["git_after_bytes"] > 0, d
PY
[ ! -e "$C_LRU/git/sparse/$PR1" ] || fail "unpinned PR1 should be evicted under --git-max-mb 0"
[ -d "$C_LRU/git/sparse/$PR3" ] || fail "live peer-pinned PR3 MUST survive --git-max-mb 0"
: > "$STOP_FIFO"
wait "$PEER_PID"
# After peer exits, stale pin is reaped and PR3 is evicted cleanly; also verify repos-v2 survives `git gc --prune=now` (P1-2)!
for rdir in "$C_LRU/git/repos-v2/"*.git; do
  git --git-dir "$rdir" gc --quiet --prune=now
done
DEAD_JSON=$(PION_CACHE_DIR="$C_LRU" PION_GIT_PRUNE_GRACE_MS=0 "$PIONC" cache prune --git-max-mb 0 --json)
python3 -S - "$DEAD_JSON" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert d["ok"] is True and d["git_evicted"] == 1 and d["git_after_bytes"] == 0, d
PY
[ ! -e "$C_LRU/git/sparse/$PR3" ] || fail "unpinned PR3 should be evicted after peer exited"
[ ! -e "$C_LRU/git/pins/90001_1700000000000_1.pin" ] || fail "stale peer pin was not reaped"
[ ! -e "$C_LRU/git/pins/90001_1700000000000_1.pin.lock" ] || fail "stale peer pin.lock was not reaped"
# Re-materialize PR3 offline straight from GC'd repos-v2/ (proves refs/pion/keep/<rev> anchored OID!)
OUT=$(PION_CACHE_DIR="$C_LRU" "$PIONC" run --locked --offline "$W/pr_app3")
[ "$OUT" = "30" ] || fail "offline re-materialize after gc+prune expected 30, got: $OUT"
# Simulate pre-PR #396 repos-v2 (no [gc] config, no refs/pion/keep/*) -> cache prune must auto-harden before eviction so subsequent git gc + --offline still works!
for rdir in "$C_LRU/git/repos-v2/"*.git; do
  rm -rf "$rdir/refs/pion"
  python3 -S - "$rdir/config" <<'PY'
import sys
p = sys.argv[1]
txt = open(p).read()
cut = txt.find("[gc]")
if cut >= 0:
    txt = txt[:cut]
open(p, "w").write(txt)
PY
done
PION_CACHE_DIR="$C_LRU" PION_GIT_PRUNE_GRACE_MS=0 "$PIONC" cache prune --git-max-mb 0 --json >/dev/null
for rdir in "$C_LRU/git/repos-v2/"*.git; do
  [ "$(git --git-dir "$rdir" config --get gc.auto)" = "0" ] || fail "cache prune failed to backfill gc.auto=0 on pre-PR repos-v2"
  git --git-dir "$rdir" gc --quiet --prune=now
done
OUT=$(PION_CACHE_DIR="$C_LRU" "$PIONC" run --locked --offline "$W/pr_app3")
[ "$OUT" = "30" ] || fail "offline re-materialize after pre-PR repos-v2 backfill + gc expected 30, got: $OUT"

# 3b. Fail-closed under ENOSPC/unreadable live peer pin (live .pin.lock with missing .pin skips all evictions)
FC_READY="$W/fc_ready.fifo"
FC_STOP="$W/fc_stop.fifo"
mkfifo "$FC_READY" "$FC_STOP"
python3 -S - "$C_LRU/git/pins" "$FC_READY" "$FC_STOP" <<'PY' &
import fcntl, os, sys
pins_dir, ready_fifo, stop_fifo = sys.argv[1:4]
os.makedirs(pins_dir, exist_ok=True)
lp = os.path.join(pins_dir, "90002_1700000000000_2.pin.lock")
dp = os.path.join(pins_dir, "90002_1700000000000_2.pin")
if os.path.exists(dp):
    os.unlink(dp)
fd = os.open(lp, os.O_CREAT | os.O_RDWR, 0o644)
fcntl.flock(fd, fcntl.LOCK_EX)
with open(ready_fifo, "w") as rf:
    rf.write("ready\n")
with open(stop_fifo, "r") as sf:
    sf.read()
os.close(fd)
PY
FC_PID=$!
read -r _ < "$FC_READY"
FC_JSON=$(PION_CACHE_DIR="$C_LRU" PION_GIT_PRUNE_GRACE_MS=0 "$PIONC" cache prune --git-max-mb 0 --json)
python3 -S - "$FC_JSON" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert d["ok"] is True and d["git_evicted"] == 0 and d["git_after_bytes"] > 0, d
PY
[ -d "$C_LRU/git/sparse/$PR3" ] || fail "fail-closed live lock without .pin must protect PR3"
: > "$FC_STOP"
wait "$FC_PID"

# 4. Default 60s grace window protects freshly-created checkouts (incl. legacy pionc without pins)
GRACE_JSON=$(PION_CACHE_DIR="$C_LRU" "$PIONC" cache prune --git-max-mb 0 --json)
python3 -S - "$GRACE_JSON" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert d["ok"] is True and d["git_evicted"] == 0 and d["git_after_bytes"] > 0, d
PY
[ -d "$C_LRU/git/sparse/$PR3" ] || fail "fresh checkout should be protected by default 60s grace window"

# 4b. Huge --git-max-mb must clamp cleanly without Int64 overflow (P2-1)
BIG_JSON=$(PION_CACHE_DIR="$C_LRU" PION_GIT_PRUNE_GRACE_MS=0 "$PIONC" cache prune --git-max-mb 9000000000000 --json)
python3 -S - "$BIG_JSON" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert d["ok"] is True and d["git_evicted"] == 0 and d["git_max_bytes"] > 0, d
PY
[ -d "$C_LRU/git/sparse/$PR3" ] || fail "huge --git-max-mb overflowed and evicted PR3"

# 5. Stale git/trash/ (with read-only files) + leftover *.tmp.* / orphan .ro / .pin.tmp.* sweep + symlink target untouched
MUST_KEEP="$W/must_survive.txt"
printf 'keep-me\n' > "$MUST_KEEP"
mkdir -p "$C_LRU/git/trash/.pion_ws.999999.1/ro_sub" "$C_LRU/git/sparse/${PR1}.tmp.999" "$C_LRU/git/pins"
: > "$C_LRU/git/trash/.pion_ws.999999.1/.lock"
printf 'stale-trash\n' > "$C_LRU/git/trash/.pion_ws.999999.1/ro_sub/ro.txt"
chmod 0444 "$C_LRU/git/trash/.pion_ws.999999.1/ro_sub/ro.txt"
chmod 0555 "$C_LRU/git/trash/.pion_ws.999999.1/ro_sub"
printf 'stale-tmp\n' > "$C_LRU/git/sparse/${PR1}.tmp.999/f.txt"
printf 'idx\n' > "$C_LRU/git/sparse/${PR1}.tmp.999.idx"
printf 'tmp-ro\n' > "$C_LRU/git/sparse/${PR1}.ro.tmp.1"
printf 'tmp-used\n' > "$C_LRU/git/sparse/${PR1}.used.tmp.1"
printf '1\n' > "$C_LRU/git/sparse/${PR1}.ro"
printf 'stale-pin-tmp\n' > "$C_LRU/git/pins/99_1.pin.tmp.1"
ln -s "$MUST_KEEP" "$C_LRU/git/sparse/not_a_rev_symlink"
ORPH_JSON=$(PION_CACHE_DIR="$C_LRU" PION_GIT_PRUNE_GRACE_MS=0 "$PIONC" cache prune --git-max-mb 0 --json)
python3 -S - "$ORPH_JSON" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert d["ok"] is True and d["orphans_removed"] >= 5, d
PY
[ ! -e "$C_LRU/git/trash/.pion_ws.999999.1" ] || fail "stale git/trash session was not reclaimed"
[ ! -e "$C_LRU/git/sparse/${PR1}.tmp.999" ] || fail "stale .tmp.999 dir was not reclaimed"
[ ! -e "$C_LRU/git/sparse/${PR1}.tmp.999.idx" ] || fail "stale .tmp.999.idx was not reclaimed"
[ ! -e "$C_LRU/git/sparse/${PR1}.ro.tmp.1" ] || fail "stale .ro.tmp.1 was not reclaimed"
[ ! -e "$C_LRU/git/sparse/${PR1}.used.tmp.1" ] || fail "stale .used.tmp.1 was not reclaimed"
[ ! -e "$C_LRU/git/sparse/${PR1}.ro" ] || fail "orphan .ro without dir was not reclaimed"
[ ! -e "$C_LRU/git/pins/99_1.pin.tmp.1" ] || fail "stale .pin.tmp.1 was not reclaimed"
[ "$(cat "$MUST_KEEP")" = "keep-me" ] || fail "symlink target was damaged!"
rm -f "$C_LRU/git/sparse/not_a_rev_symlink"

# 6. Truly read-only --offline git cache mount (no pins/ & no pins.flock, git/ chmod 0555) exercises pin/touch no-op
PION_CACHE_DIR="$C_LRU" "$PIONC" fetch --locked --offline --json "$W/pr_app3" >/dev/null
rm -rf "$C_LRU/git/pins" "$C_LRU/git/pins.flock"
chmod 0555 "$C_LRU/git/sparse" "$C_LRU/git"
OUT=$(PION_CACHE_DIR="$C_LRU" PION_GIT_LRU_TOUCH_MS=0 "$PIONC" run --locked --offline "$W/pr_app3")
chmod 0755 "$C_LRU/git" "$C_LRU/git/sparse"
[ "$OUT" = "30" ] || fail "read-only offline git cache run expected 30, got: $OUT"
[ ! -e "$C_LRU/git/pins.flock" ] || fail "read-only git cache should not have created pins.flock"

# 7. Concurrent real builders + aggressive --git-max-mb 0 pruners (4 rounds, 0 failures)
C_RACE="$W/cache_race"
PION_CACHE_DIR="$C_RACE" "$PIONC" fetch --locked --json "$W/pr_app1" >/dev/null
for rk in 1 2 3 4; do
  (PION_CACHE_DIR="$C_RACE" "$PIONC" run --locked "$W/pr_app1" > "$W/r${rk}_b1.out" 2>&1; echo $? > "$W/r${rk}_b1.rc") &
  (PION_CACHE_DIR="$C_RACE" "$PIONC" run --locked "$W/pr_app2" > "$W/r${rk}_b2.out" 2>&1; echo $? > "$W/r${rk}_b2.rc") &
  (PION_CACHE_DIR="$C_RACE" PION_GIT_PRUNE_GRACE_MS=0 "$PIONC" cache prune --git-max-mb 0 --json > "$W/r${rk}_pr.out" 2>&1; echo $? > "$W/r${rk}_pr.rc") &
  wait
  [ "$(cat "$W/r${rk}_b1.rc")" = "0" ] || fail "race iter $rk b1 failed: $(cat "$W/r${rk}_b1.out")"
  [ "$(cat "$W/r${rk}_b2.rc")" = "0" ] || fail "race iter $rk b2 failed: $(cat "$W/r${rk}_b2.out")"
  [ "$(cat "$W/r${rk}_pr.rc")" = "0" ] || fail "race iter $rk prune failed: $(cat "$W/r${rk}_pr.out")"
  [ "$(tail -n1 "$W/r${rk}_b1.out")" = "10" ] || fail "race iter $rk b1 bad output"
  [ "$(tail -n1 "$W/r${rk}_b2.out")" = "20" ] || fail "race iter $rk b2 bad output"
done

# 8. Invalid --git-max-mb CLI flags & env values rejected cleanly with JSON ok:false
for bad_cmd in "cache prune --git-max-mb -1 --json" "cache prune --git-max-mb abc --json" "cache stats --git-max-mb 1 --json"; do
  if PION_CACHE_DIR="$C_RACE" "$PIONC" $bad_cmd > "$W/bad_arg.out" 2>&1; then
    fail "expected failure for: pionc $bad_cmd"
  fi
  grep -q '"ok":false' "$W/bad_arg.out" || fail "expected ok:false for $bad_cmd: $(cat "$W/bad_arg.out")"
done
if PION_CACHE_DIR="$C_RACE" PION_GIT_CACHE_MAX_KB=bogus "$PIONC" cache prune --json > "$W/bad_env.out" 2>&1; then
  fail "expected failure for PION_GIT_CACHE_MAX_KB=bogus"
fi
grep -q '"ok":false' "$W/bad_env.out" || fail "expected ok:false for PION_GIT_CACHE_MAX_KB=bogus: $(cat "$W/bad_env.out")"
# 9. PID-namespace collision test (two PID-1 containers sharing cache + concurrent host prune)
if command -v unshare >/dev/null 2>&1 && unshare -Urpf --mount-proc --kill-child true 2>/dev/null; then
  C_NS="$W/cache_ns"
  mk_pr_app pr_ns_slow v1 "$PR1" "packages/p" p p_val
  cat > "$W/pr_ns_slow/src/main.pion" <<'PION'
import "p"
pub fn main(world : World) -> Int {
  let v = p::p_val()
  sleep_ms(world, 1500)
  io_println(world, v.to_string())
  0
}
PION
  PION_CACHE_DIR="$C_NS" "$PIONC" fetch --locked --json "$W/pr_ns_slow" >/dev/null
  PION_CACHE_DIR="$C_NS" "$PIONC" fetch --locked --json "$W/pr_app1" >/dev/null
  rm -f "$C_NS/git/pins/"* "$C_NS/pins/"*
  (PION_CACHE_DIR="$C_NS" timeout -k 2 15 unshare -Urpf --mount-proc --kill-child "$PIONC" run --locked "$W/pr_ns_slow" > "$W/ns_a.out" 2>&1; echo $? > "$W/ns_a.rc") &
  NS_A_PID=$!
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30; do
    if ls "$C_NS/git/pins/1_"*.pin >/dev/null 2>&1; then break; fi
    sleep 0.05
  done
  ls "$C_NS/git/pins/1_"*.pin >/dev/null 2>&1 || fail "PID-1 container A did not create 1_*.pin"
  PION_CACHE_DIR="$C_NS" timeout -k 2 10 unshare -Urpf --mount-proc --kill-child "$PIONC" run --locked "$W/pr_app1" > "$W/ns_b.out" 2>&1 || fail "PID-1 container B deadlocked or failed: $(cat "$W/ns_b.out")"
  [ "$(tail -n1 "$W/ns_b.out")" = "10" ] || fail "PID-1 container B bad output: $(cat "$W/ns_b.out")"
  NS_PR=$(PION_CACHE_DIR="$C_NS" PION_GIT_PRUNE_GRACE_MS=0 timeout -k 2 10 "$PIONC" cache prune --git-max-mb 0 --json) || fail "host prune blocked while PID-1 container live"
  printf '%s' "$NS_PR" | grep -q '"git_evicted":0' || fail "host prune evicted live PID-1 container rev: $NS_PR"
  [ -d "$C_NS/git/sparse/$PR1" ] || fail "PR1 sparse checkout vanished while PID-1 container A live"
  wait "$NS_A_PID"
  [ "$(cat "$W/ns_a.rc")" = "0" ] || fail "PID-1 container A failed: $(cat "$W/ns_a.out")"
  [ "$(tail -n1 "$W/ns_a.out")" = "10" ] || fail "PID-1 container A bad output: $(cat "$W/ns_a.out")"
  NS_PR2=$(PION_CACHE_DIR="$C_NS" PION_GIT_PRUNE_GRACE_MS=0 timeout -k 2 10 "$PIONC" cache prune --git-max-mb 0 --json)
  printf '%s' "$NS_PR2" | grep -q '"git_evicted":1' || fail "post-exit prune did not evict PR1: $NS_PR2"
else
  echo "SKIP: unshare -Urpf --mount-proc --kill-child unavailable on this host"
fi
echo "git cache prune (LRU, .used refresh, superseded sparse, live peer-pin, ENOSPC fail-closed, gc+offline, overflow clamp, trash/tmp sweep, RO offline, concurrent race, PID-ns) -> OK"
) > "$W/group5.log" 2>&1 &
GROUP_PIDS="$GROUP_PIDS $!"

# === Group 6: git dependency planning spawns bounded git work and fails closed ===
# One sparse closure costs one `ls-tree -r -t -z` + one `cat-file --batch` per
# dependency level (not several git runs per file), a warm locked rebuild runs
# no git at all, and every symlink / missing / corrupt case still lands where
# the per-file path used to: full checkout, a clear error, or a refusal.
(
set -eu
G6="$W/g6"
mkdir -p "$G6"
G6_GIT_LOG="$G6/git.log"
mkdir -p "$G6/shim"
cat > "$G6/shim/git" <<SH
#!/bin/sh
echo "\$*" >> "$G6_GIT_LOG"
exec "$REAL_GIT" "\$@"
SH
chmod +x "$G6/shim/git"
git_runs() { # git_runs <cmd...>: run with the counting shim; sets G6_N
  : > "$G6_GIT_LOG"
  PATH="$G6/shim:$PATH" "$@"
  G6_N=$(wc -l < "$G6_GIT_LOG" | tr -d ' ')
}

# Monorepo: libs/l6a -> workspace dep libs/l6b (a second dependency level),
# libs/l6b carries a nested fixture manifest that must never be read, and the
# root has `alias -> libs` (a symlinked ancestor for subdir `alias/l6a`).
R6="$G6/mono"
mkdir -p "$R6/libs/l6a/src" "$R6/libs/l6b/src" "$R6/libs/l6b/fixtures/inner" "$R6/libs/unused6/src"
printf '*.data eol=crlf\n' > "$R6/.gitattributes"
cat > "$R6/pion.toml" <<'TOML'
[workspace]
members = ["libs/*"]

[workspace.dependencies]
l6b = { path = "libs/l6b" }
TOML
cat > "$R6/libs/l6a/pion.toml" <<'TOML'
[package]
name = "l6a"
version = "0.1.0"

[dependencies]
l6b = { workspace = true }
TOML
cat > "$R6/libs/l6a/src/lib.pion" <<'PION'
import "l6b"
pub fn l6a_val() -> Int { l6b::l6b_val() + 1 }
PION
cat > "$R6/libs/l6b/pion.toml" <<'TOML'
[package]
name = "l6b"
version = "0.1.0"
TOML
cat > "$R6/libs/l6b/src/lib.pion" <<'PION'
pub fn l6b_val() -> Int { 60 }
PION
printf 'not a manifest [[[\n' > "$R6/libs/l6b/fixtures/inner/pion.toml"
cat > "$R6/libs/unused6/pion.toml" <<'TOML'
[package]
name = "unused6"
version = "0.1.0"
TOML
printf 'pub fn u() -> Int { 0 }\n' > "$R6/libs/unused6/src/lib.pion"
printf 'fixture\n' > "$R6/README.md"
ln -s libs "$R6/alias"
mkdir -p "$R6/indirect/src"
cp "$R6/libs/l6b/src/lib.pion" "$R6/indirect/src/"
ln -s ../libs/l6b/pion.toml "$R6/indirect/pion.toml"
$G -C "$R6" init -q
$G -C "$R6" add .
$G -C "$R6" commit -q -m g6v1
$G -C "$R6" tag g6-v1
R6V1=$(git -C "$R6" rev-parse HEAD)
# v2: a symlink inside the second-level package libs/l6b.
ln -s ../../README "$R6/libs/l6b/link.txt"
$G -C "$R6" add .
$G -C "$R6" commit -q -m g6v2
$G -C "$R6" tag g6-v2
R6V2=$(git -C "$R6" rev-parse HEAD)

g6_app() { # g6_app <dir> <dep spec>
  mkdir -p "$1/src"
  cat > "$1/pion.toml" <<TOML
[package]
name = "g6app"
version = "0.1.0"

[dependencies]
l6a = { $2 }
TOML
  cat > "$1/src/main.pion" <<'PION'
import "l6a"
pub fn main(world : World) -> Int {
  io_println(world, l6a::l6a_val().to_string())
  0
}
PION
}

# A. Cold sparse resolve: init + remote + fetch + rev-parse + 2 x (ls-tree +
#    cat-file --batch) + checkout = 9 git runs; warm locked rebuild = 0.
g6_app "$G6/app_a" "git = \"$R6\", tag = \"g6-v1\", subdir = \"libs/l6a\""
C6A="$G6/cache_a"
git_runs env PION_CACHE_DIR="$C6A" "$PIONC" build -o "$G6/a.bin" "$G6/app_a"
[ "$("$G6/a.bin")" = "61" ] || fail "g6 A: expected 61"
[ "$G6_N" -le 9 ] || fail "g6 A: cold sparse resolve ran $G6_N git processes (budget 9): $(cat "$G6_GIT_LOG")"
SP6="$C6A/git/sparse/$R6V1"
[ -f "$SP6/libs/l6a/pion.toml" ] && [ -f "$SP6/libs/l6b/pion.toml" ] || fail "g6 A: sparse closure incomplete"
[ -f "$SP6/pion.toml" ] && [ -f "$SP6/.gitattributes" ] || fail "g6 A: ancestor manifest/attributes missing"
[ ! -e "$SP6/libs/unused6" ] && [ ! -e "$SP6/alias" ] || fail "g6 A: sparse checkout leaked unrelated paths"
[ ! -e "$C6A/git/checkouts/$R6V1" ] || fail "g6 A: pure-Pion closure must stay sparse"
grep -qx 'sub:libs/l6a' "$SP6.ro" || fail "g6 A: seal missing sub:libs/l6a"
git_runs env PION_CACHE_DIR="$C6A" "$PIONC" build -o "$G6/a2.bin" "$G6/app_a"
[ "$G6_N" = 0 ] || fail "g6 A: warm locked rebuild ran git $G6_N times: $(cat "$G6_GIT_LOG")"
git_runs env PION_CACHE_DIR="$C6A" "$PIONC" build --offline --locked -o "$G6/a3.bin" "$G6/app_a"
[ "$G6_N" = 0 ] || fail "g6 A: warm --offline --locked rebuild ran git $G6_N times"

# B. Symlinked ancestor (`alias -> libs`): the manifest is not in the tree at
#    `alias/l6a`, so the dep falls back to a full checkout that resolves it.
g6_app "$G6/app_b" "git = \"$R6\", tag = \"g6-v1\", subdir = \"alias/l6a\""
C6B="$G6/cache_b"
OUT=$(PION_CACHE_DIR="$C6B" "$PIONC" run "$G6/app_b")
[ "$OUT" = "61" ] || fail "g6 B: expected 61 through the symlinked ancestor, got $OUT"
grep -qx '1' "$C6B/git/checkouts/$R6V1.ro" || fail "g6 B: symlinked ancestor must force a full checkout"
[ ! -e "$C6B/git/sparse/$R6V1" ] || fail "g6 B: symlinked ancestor must not seal a sparse checkout"

# C. A symlink inside the second-level package (found by the second listing).
g6_app "$G6/app_c" "git = \"$R6\", tag = \"g6-v2\", subdir = \"libs/l6a\""
C6C="$G6/cache_c"
OUT=$(PION_CACHE_DIR="$C6C" "$PIONC" run "$G6/app_c")
[ "$OUT" = "61" ] || fail "g6 C: expected 61, got $OUT"
grep -qx '1' "$C6C/git/checkouts/$R6V2.ro" || fail "g6 C: symlink in a dependency level must force a full checkout"
[ ! -e "$C6C/git/sparse/$R6V2" ] || fail "g6 C: symlink in a dependency level must not seal sparse"

# D. A subdir with no manifest: the precise error, and nothing materialized.
g6_app "$G6/app_d" "git = \"$R6\", tag = \"g6-v1\", subdir = \"libs/nope\""
C6D="$G6/cache_d"
D_OUT=$(run_fail env PION_CACHE_DIR="$C6D" "$PIONC" build --json -o "$G6/d.bin" "$G6/app_d")
expect "$D_OUT" 'no pion.toml at subdir `libs/nope`' "g6 D"
expect "$D_OUT" "stage=materialize rev=$R6V1 elapsed=[0-9][0-9]*ms" "g6 D checkout context"
[ ! -e "$C6D/git/sparse/$R6V1" ] && [ ! -e "$C6D/git/checkouts/$R6V1" ] || fail "g6 D: missing subdir materialized a checkout"
[ ! -e "$G6/app_d/pion.lock" ] || fail "g6 D: failed resolve wrote pion.lock"

# D2. A restored full seal can outlive some of its packages. Both bare
# mirrors start empty. Fetch exactly the pin, even though HEAD has moved.
g6_pin() {
  g6_app "$1" "git = \"file://$R6\", tag = \"g6-v1\", subdir = \"$2\""
  printf 'version = 1\n\n[[package]]\nname = "l6a"\ngit = "file://%s"\nref = "tag:g6-v1"\nrev = "%s"\nsubdir = "%s"\n' \
    "$R6" "$R6V1" "$2" > "$1/pion.lock"
}
# Fetch diagnostics distinguish a missing pin, a failed transport and a missing ref.
(
  D="$G6/diag"
  mkdir -p "$D"
  D=$(cd "$D" && pwd -P)
  export PION_CACHE_DIR="$D/cas" PION_GIT_CACHE_DIR="$D/mirrors"
  hint='PION_DEP_CACHE_DIR overrides PION_CACHE_DIR for git mirrors; set PION_GIT_CACHE_DIR to isolate'
  check_fetch_error() { # stage pin root source cause
    msg=$(run_fail "$PIONC" fetch "$D/app" 2>&1)
    for part in "git dependency \`l6a\`: $5" "stage=$1 $2" "cache=$3 (from $4; override with PION_GIT_CACHE_DIR)"; do
      printf '%s\n' "$msg" | grep -Fq "$part" || fail "missing $part in $msg"
    done
    expect "$msg" 'elapsed=[0-9][0-9]*ms' "fetch duration"
    case "$4:$msg" in
      PION_DEP_CACHE_DIR:*"$hint"*) ;;
      PION_DEP_CACHE_DIR:*|*"$hint"*) fail "wrong cache override hint: $msg" ;;
    esac
  }
  missing=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  g6_pin "$D/app" libs/l6a
  sed "s/$R6V1/$missing/" "$D/app/pion.lock" > "$D/pin"
  mv "$D/pin" "$D/app/pion.lock"
  check_fetch_error rev-verify "rev=$missing" "$D/mirrors" PION_GIT_CACHE_DIR "locked rev $missing not found in file://$R6"
  rm "$D/app/pion.lock"
  g6_app "$D/app" "git = \"file://$R6\", tag = \"absent\""
  check_fetch_error ref-resolve ref=tag:absent "$D/mirrors" PION_GIT_CACHE_DIR "cannot resolve tag:absent in file://$R6"
  g6_app "$D/app" "git = \"file://$D/absent.git\", branch = \"main\""
  cause="git fetch file://$D/absent.git failed"
  check_fetch_error fetch ref=branch:main "$D/mirrors" PION_GIT_CACHE_DIR "$cause"
  unset PION_GIT_CACHE_DIR
  check_fetch_error fetch ref=branch:main "$D/cas/git" PION_CACHE_DIR "$cause"
  export PION_DEP_CACHE_DIR="$D/deps"
  check_fetch_error fetch ref=branch:main "$D/deps/git" PION_DEP_CACHE_DIR "$cause"
)
g6_pin "$G6/partial" libs/l6a
GC6="$G6/restore/git"
FC6="$GC6/checkouts/$R6V1"
SC6="$GC6/sparse/$R6V1"
mkdir -p "$FC6/libs/unused6"
printf '1\n' > "$FC6.ro"
KEY6=$(basename "$C6A"/git/repos-v2/*.git)
for bucket in repos repos-v2; do
  $G init -q --bare "$GC6/$bucket/$KEY6"
done
for source in PION_GIT_CACHE_DIR PION_DEP_CACHE_DIR PION_CACHE_DIR; do
  root="$G6/restore"
  if [ "$source" = PION_GIT_CACHE_DIR ]; then root="$GC6"; fi
  D_OUT=$(run_fail env "$source=$root" "$PIONC" fetch --locked --offline "$G6/partial" 2>&1)
  expect "$D_OUT" 'incomplete local git checkout' "g6 D2"
  expect "$D_OUT" "$FC6" "g6 D2 checkout"
  expect "$D_OUT" 'libs/l6a/pion.toml' "g6 D2 missing manifest"
  expect "$D_OUT" "from $source" "g6 D2 cache source"
  expect "$D_OUT" '--offline prevents fetching' "g6 D2 offline"
  case "$D_OUT" in *"no pion.toml at"*) fail "g6 D2: blamed upstream: $D_OUT";; esac
done
git_runs env PION_GIT_CACHE_DIR="$GC6" "$PIONC" build --locked -o "$G6/repair.bin" "$G6/partial"
grep -q " fetch .*+$R6V1:refs/pion/keep/$R6V1" "$G6_GIT_LOG" || fail "g6 D2: missing pinned fetch"
[ "$("$G6/repair.bin")" = 61 ] && [ -f "$SC6/libs/l6a/pion.toml" ] || fail "g6 D2: sparse repair"
[ ! -e "$FC6/libs/l6a" ] || fail "g6 D2: sparse repair touched the full tree"
PION_GIT_PRUNE_GRACE_MS=0 PION_GIT_CACHE_DIR="$GC6" "$PIONC" cache prune --git-max-mb 64 >/dev/null
git_runs env PION_GIT_CACHE_DIR="$GC6" "$PIONC" fetch --locked "$G6/partial" >/dev/null
[ "$G6_N" = 0 ] || fail "g6 D2: warm sparse repair ran git $G6_N times"
# Stale sparse seal, then a missing transitive path package, with only
# the legacy mirror left. Neither recovery may edit the consumer lock.
mv "$GC6/repos-v2/$KEY6" "$G6/mirror"
mv "$GC6/repos/$KEY6" "$GC6/repos-v2/$KEY6"
mv "$G6/mirror" "$GC6/repos/$KEY6"
cp "$G6/partial/pion.lock" "$G6/saved.lock"
for sub in l6a l6b; do
  rm -rf "$SC6/libs/$sub"
  OUT=$(PION_GIT_CACHE_DIR="$GC6" "$PIONC" run --locked --offline "$G6/partial")
  [ "$OUT" = 61 ] && [ -f "$SC6/libs/$sub/pion.toml" ] || fail "g6 D2: missing $sub"
done
cmp "$G6/partial/pion.lock" "$G6/saved.lock"

# D3. A symlinked ancestor forces a full plan. Restore into the existing
# directory without replacing even a tracked file held by a concurrent reader.
g6_pin "$G6/partial_full" alias/l6a
GC6F="$G6/full_restore"
FC6F="$GC6F/checkouts/$R6V1"
mkdir -p "$FC6F"
# A dangling in-repo directory link becomes valid when its target arrives.
ln -s libs "$FC6F/alias"
printf '1\n' > "$FC6F.ro"
D_OUT=$(run_fail env PION_GIT_CACHE_DIR="$GC6F" "$PIONC" fetch --locked --offline "$G6/partial_full" 2>&1)
expect "$D_OUT" 'incomplete local git checkout' "g6 D3: dangling directory symlink"
OLD6="$FC6F/README.md"
cp "$R6/README.md" "$OLD6"
chmod a-w "$OLD6"
ln "$OLD6" "$G6/reader"
OUT=$(PION_GIT_CACHE_DIR="$GC6F" "$PIONC" run --locked "$G6/partial_full")
[ "$OUT" = 61 ] || fail "g6 D3: full repair expected 61, got $OUT"
python3 -S - "$OLD6" "$G6/reader" "$FC6F" <<'PY'
import os, sys
old, reader, root = sys.argv[1:]
assert os.path.samefile(old, reader)
assert open(root + ".ro", "rb").read() == b"1\n"
for f in (old, root + "/alias/l6a/pion.toml", root + "/libs/l6b/src/lib.pion"):
    assert not os.stat(f).st_mode & 0o222, f
PY
git_runs env PION_GIT_CACHE_DIR="$GC6F" "$PIONC" fetch --locked --offline "$G6/partial_full" >/dev/null
[ "$G6_N" = 0 ] || fail "g6 D3: warm full repair ran git $G6_N times"
rm -f "$FC6F/libs/l6b/pion.toml"
OUT=$(PION_GIT_CACHE_DIR="$GC6F" "$PIONC" run --locked --offline "$G6/partial_full")
[ "$OUT" = 61 ] || fail "g6 D3: missing path package in a full tree"
g6_pin "$G6/absent" libs/nope
D_OUT=$(run_fail env PION_GIT_CACHE_DIR="$GC6F" "$PIONC" fetch --locked --offline "$G6/absent" 2>&1)
expect "$D_OUT" 'no pion.toml at subdir `libs/nope`' "g6 D3: upstream missing with local mirror"
# An escape remains an error even if another checkout can supply the package.
ln -s "$R6/libs/l6a" "$FC6/libs/l6a"
D_OUT=$(run_fail env PION_GIT_CACHE_DIR="$GC6" "$PIONC" fetch --locked --offline "$G6/partial" 2>&1)
expect "$D_OUT" 'subdir escapes the repository' "g6 D3: escaped full checkout"
echo "partial full and sparse restores, locked path repair, cache source and zero-git reuse -> OK"

# D4. A regular file cannot be a package or an ancestor of one. A warm
# full checkout must give the same upstream error as a clean cold cache.
for sub in README.md README.md/sub; do
  g6_pin "$G6/file_app" "$sub"
  for cache in "$G6/cold-$sub" "$GC6F"; do
    D_OUT=$(run_fail env PION_GIT_CACHE_DIR="$cache" "$PIONC" fetch --locked "$G6/file_app" 2>&1)
    expect "$D_OUT" "no pion.toml at subdir \`$sub\`" "g6 D4: $sub"
  done
done

# D5. A merge that encounters a type conflict must not have published
# any new manifest, even in another subtree. Retry with the conflict gone.
GC5="$G6/conflict"
FC5="$GC5/checkouts/$R6V1"
mkdir -p "$FC5/libs/l6a" "$FC5/libs/l6b/src/lib.pion"
printf '1\n' > "$FC5.ro"
D_OUT=$(run_fail env PION_GIT_CACHE_DIR="$GC5" "$PIONC" fetch --locked "$G6/partial_full" 2>&1)
expect "$D_OUT" 'merge type conflict' "g6 D5: deliberate conflict"
[ -z "$(find "$FC5" -name pion.toml -print)" ] || fail "g6 D5: published a manifest before all sources"
rmdir "$FC5/libs/l6b/src/lib.pion"
OUT=$(PION_GIT_CACHE_DIR="$GC5" "$PIONC" run --locked --offline "$G6/partial_full")
[ "$OUT" = 61 ] || fail "g6 D5: interrupted merge recovery"

# D6. A package that inherits a workspace dependency survived a restore,
# but its root workspace manifest did not. Recover it from the pinned root.
GCW="$G6/workspace"
FCW="$GCW/checkouts/$R6V1"
mkdir -p "$FCW/libs"
cp -R "$R6/libs/l6a" "$FCW/libs/"
printf '1\n' > "$FCW.ro"
D_OUT=$(run_fail env PION_GIT_CACHE_DIR="$GCW" "$PIONC" fetch --locked --offline "$G6/partial" 2>&1)
expect "$D_OUT" 'incomplete local git checkout' "g6 D6: missing workspace offline"
expect "$D_OUT" 'missing pion.toml' "g6 D6: root manifest"
OUT=$(PION_GIT_CACHE_DIR="$GCW" "$PIONC" run --locked "$G6/partial")
[ "$OUT" = 61 ] && [ -f "$FCW/pion.toml" ] || fail "g6 D6: workspace recovery"

# The recovered workspace can live in a different bucket from the member.
SCW="$GCW/sparse/$R6V1"
mkdir -p "$SCW/libs"
mv "$FCW/libs/l6a" "$SCW/libs/"
printf 'sub:libs/l6a\n' > "$SCW.ro"
OUT=$(PION_GIT_CACHE_DIR="$GCW" "$PIONC" run --locked --offline "$G6/partial")
[ "$OUT" = 61 ] || fail "g6 D6: workspace recovery across buckets"
rm -f "$FCW/libs/l6b/pion.toml"
OUT=$(PION_GIT_CACHE_DIR="$GCW" "$PIONC" run --locked --offline "$G6/partial")
[ "$OUT" = 61 ] && [ -f "$SCW/libs/l6b/pion.toml" ] || fail "g6 D6: inherited path repair"
cmp "$G6/partial/pion.lock" "$G6/saved.lock"

# D6b. A repository may have no root manifest. Recover the closest
# declaring workspace, even if the member survived only in the sparse tree.
(
  N="$G6/nested"
  mkdir -p "$N/subrepo/libs"
  cp -R "$R6/libs/l6a" "$R6/libs/l6b" "$N/subrepo/libs/"
  cp "$R6/pion.toml" "$N/subrepo/"
  R6="$N"
  $G -C "$N" init -q
  $G -C "$N" add .
  $G -C "$N" commit -q -m nested
  $G -C "$N" tag g6-v1
  R6V1=$(git -C "$N" rev-parse HEAD)
  g6_pin "$G6/nested_app" subrepo/libs/l6a
  cp "$G6/nested_app/pion.lock" "$G6/nested.lock"
  export PION_GIT_CACHE_DIR="$G6/nested_cache"
  full="$PION_GIT_CACHE_DIR/checkouts/$R6V1"
  sparse="$PION_GIT_CACHE_DIR/sparse/$R6V1"
  mkdir -p "$full/subrepo/libs"
  cp -R "$N/subrepo/libs/l6a" "$full/subrepo/libs/"
  printf '1\n' > "$full.ro"
  D_OUT=$(run_fail "$PIONC" fetch --locked --offline "$G6/nested_app" 2>&1)
  expect "$D_OUT" 'incomplete local git checkout' "g6 D6b: missing nested workspace offline"
  expect "$D_OUT" 'from PION_GIT_CACHE_DIR' "g6 D6b: cache source"
  OUT=$("$PIONC" run --locked "$G6/nested_app")
  [ "$OUT" = 61 ] && [ -f "$full/subrepo/pion.toml" ] && [ ! -e "$full/pion.toml" ] || fail "g6 D6b: nested repair"
  mkdir -p "$sparse/subrepo/libs"
  mv "$full/subrepo/libs/l6a" "$sparse/subrepo/libs/"
  printf 'sub:subrepo/libs/l6a\n' > "$sparse.ro"
  mv "$PION_GIT_CACHE_DIR/repos-v2" "$G6/nested_mirror"
  git_runs "$PIONC" fetch --locked --offline "$G6/nested_app" >/dev/null
  [ "$G6_N" = 0 ] || fail "g6 D6b: cached nested workspace ran git"
  cmp "$G6/nested_app/pion.lock" "$G6/nested.lock"
  echo "nested workspace without root manifest, split cache and offline reuse -> OK"
)

# D6c. A real missing workspace must retain the workspace diagnostic.
(
  N="$G6/no_workspace"
  mkdir -p "$N/subrepo/libs"
  cp -R "$R6/libs/l6a" "$N/subrepo/libs/"
  R6="$N"
  $G -C "$N" init -q
  $G -C "$N" add .
  $G -C "$N" commit -q -m no-workspace
  $G -C "$N" tag g6-v1
  R6V1=$(git -C "$N" rev-parse HEAD)
  g6_pin "$G6/no_ws_app" subrepo/libs/l6a
  export PION_GIT_CACHE_DIR="$G6/no_ws_cache"
  full="$PION_GIT_CACHE_DIR/checkouts/$R6V1"
  mkdir -p "$full"
  cp -R "$N/subrepo" "$full/"
  printf '1\n' > "$full.ro"
  : > "$G6_GIT_LOG"
  D_OUT=$(run_fail env PATH="$G6/shim:$PATH" "$PIONC" fetch --locked "$G6/no_ws_app" 2>&1)
  if grep -q ' checkout ' "$G6_GIT_LOG"; then fail "g6 D6c: unnecessary full checkout"; fi
  expect "$D_OUT" "dependency 'l6b' marked workspace = true but no enclosing \[workspace\] pion.toml found" "g6 D6c"
  echo "missing workspace diagnostic without root manifest -> OK"
)

# D7. With no mirrors, preserve a sparse transitive path package until
# the full checkout actually contains it. Accept both LF and CRLF seals.
grep -qx 'sub:libs/l6b' "$SP6.ro" || fail "g6 D7: unsealed transitive package"
C7R="$G6/closure"
SP7="$C7R/git/sparse/$R6V1"
FC7="$C7R/git/checkouts/$R6V1"
mkdir -p "$C7R/git/sparse" "$FC7/libs"
cp -R "$SP6" "$SP7"
python3 -S -c 'import sys; sys.stdout.buffer.write(sys.stdin.buffer.read().replace(b"\n", b"\r\n"))' < "$SP6.ro" > "$SP7.ro"
cp -R "$SP6/libs/l6a" "$FC7/libs/"
cp "$SP6/pion.toml" "$FC7/pion.toml"
printf '1\n' > "$FC7.ro"
PION_CACHE_DIR="$C7R" PION_GIT_PRUNE_GRACE_MS=0 "$PIONC" cache prune --git-max-mb 64 >/dev/null
git_runs env PION_CACHE_DIR="$C7R" "$PIONC" fetch --locked --offline "$G6/app_a" >/dev/null
[ "$G6_N" = 0 ] && [ -f "$SP7/libs/l6b/pion.toml" ] || fail "g6 D7: lost transitive package"
cp -R "$SP6/libs/l6b" "$FC7/libs/"
PION_CACHE_DIR="$C7R" PION_GIT_PRUNE_GRACE_MS=0 "$PIONC" cache prune --git-max-mb 64 >/dev/null
[ ! -e "$SP7" ] || fail "g6 D7: CRLF seal prevented reclamation"

# D8. Dangling manifest symlink, escape, and cycle, without any mirror.
GC8="$G6/dangling"
FC8="$GC8/checkouts/$R6V1"
mkdir -p "$FC8/indirect"
printf '1\n' > "$FC8.ro"
g6_pin "$G6/indirect" indirect
for f in pion.toml pion.lock src/main.pion; do
  sed 's/l6a/l6b/g' "$G6/indirect/$f" > "$G6/subst"
  mv "$G6/subst" "$G6/indirect/$f"
done
mkdir "$FC8/indirect/pion.toml"
D_OUT=$(run_fail env PION_GIT_CACHE_DIR="$GC8" "$PIONC" fetch --locked --offline "$G6/indirect" 2>&1)
expect "$D_OUT" 'cannot access a regular git manifest' "g6 D8: directory as manifest"
rmdir "$FC8/indirect/pion.toml"
ln -s ../libs/l6b/pion.toml "$FC8/indirect/pion.toml"
D_OUT=$(run_fail env PION_GIT_CACHE_DIR="$GC8" "$PIONC" fetch --locked --offline "$G6/indirect" 2>&1)
expect "$D_OUT" 'incomplete local git checkout' "g6 D8: dangling manifest"
ln -sf ../../../outside "$FC8/indirect/pion.toml"
D_OUT=$(run_fail env PION_GIT_CACHE_DIR="$GC8" "$PIONC" fetch --locked --offline "$G6/indirect" 2>&1)
expect "$D_OUT" 'escapes the repository' "g6 D8: escaping manifest"
ln -sf pion.toml "$FC8/indirect/pion.toml"
D_OUT=$(run_fail env PION_GIT_CACHE_DIR="$GC8" "$PIONC" fetch --locked --offline "$G6/indirect" 2>&1)
expect "$D_OUT" 'cannot resolve path' "g6 D8: cyclic manifest"
ln -sf ../libs/l6b/pion.toml "$FC8/indirect/pion.toml"
OUT=$(PION_GIT_CACHE_DIR="$GC8" "$PIONC" run --locked "$G6/indirect")
[ "$OUT" = 60 ] && [ -L "$FC8/indirect/pion.toml" ] || fail "g6 D8: manifest symlink recovery"
echo "file subdirs, deferred manifests, workspace repair, transitive CRLF seals and dangling links -> OK"

# E. Root `pion.toml` is a symlink: an ancestor manifest that is a link forces full.
R6S="$G6/symroot"
mkdir -p "$R6S/pkg/src"
printf '[workspace]\nmembers = ["pkg"]\n' > "$R6S/real.toml"
ln -s real.toml "$R6S/pion.toml"
cat > "$R6S/pkg/pion.toml" <<'TOML'
[package]
name = "l6a"
version = "0.1.0"
TOML
printf 'pub fn l6a_val() -> Int { 62 }\n' > "$R6S/pkg/src/lib.pion"
$G -C "$R6S" init -q
$G -C "$R6S" add .
$G -C "$R6S" commit -q -m symroot
R6SV=$(git -C "$R6S" rev-parse HEAD)
g6_app "$G6/app_e" "git = \"$R6S\", rev = \"$R6SV\", subdir = \"pkg\""
C6E="$G6/cache_e"
OUT=$(PION_CACHE_DIR="$C6E" "$PIONC" run "$G6/app_e")
[ "$OUT" = "62" ] || fail "g6 E: expected 62, got $OUT"
grep -qx '1' "$C6E/git/checkouts/$R6SV.ro" || fail "g6 E: symlinked ancestor pion.toml must force a full checkout"

# F. Concurrent cold resolves of one closure into one cache: both pin and
#    succeed, one consistent seal, no leftover temporaries.
g6_app "$G6/app_f1" "git = \"$R6\", tag = \"g6-v1\", subdir = \"libs/l6a\""
g6_app "$G6/app_f2" "git = \"$R6\", tag = \"g6-v1\", subdir = \"libs/l6a\""
C6F="$G6/cache_f"
PION_CACHE_DIR="$C6F" "$PIONC" build -o "$G6/f1.bin" "$G6/app_f1" > "$G6/f1.log" 2>&1 &
F1=$!
PION_CACHE_DIR="$C6F" "$PIONC" build -o "$G6/f2.bin" "$G6/app_f2" > "$G6/f2.log" 2>&1 &
F2=$!
wait "$F1" || fail "g6 F: first concurrent build failed: $(cat "$G6/f1.log")"
wait "$F2" || fail "g6 F: second concurrent build failed: $(cat "$G6/f2.log")"
[ "$("$G6/f1.bin")" = "61" ] && [ "$("$G6/f2.bin")" = "61" ] || fail "g6 F: concurrent builds disagree"
grep -qx 'sub:libs/l6a' "$C6F/git/sparse/$R6V1.ro" || fail "g6 F: concurrent seal missing sub:libs/l6a"
! ls -d "$C6F/git/sparse/"*.tmp.* >/dev/null 2>&1 || fail "g6 F: concurrent resolve left temporaries"

# G. Corrupt objects fail closed: with the sparse checkout gone and every
#    object of the cached repo (loose or packed) zeroed, an offline locked
#    build must fail and seal nothing.
SPA="$C6A/git/sparse/$R6V1"
chmod -R u+w "$SPA"
rm -rf "$SPA" "$SPA.ro"
python3 -S - "$C6A/git/repos-v2" <<'PY'
import os, sys
n_files = 0
for root, _dirs, files in os.walk(sys.argv[1]):
    if os.sep + "objects" not in root or root.endswith(os.sep + "info"):
        continue
    for name in files:
        p = os.path.join(root, name)
        if name.endswith(".idx") or name.endswith(".rev"):
            continue
        os.chmod(p, 0o644)
        size = os.path.getsize(p)
        with open(p, "r+b") as f:
            if name.endswith(".pack"):
                f.seek(12)
                f.write(bytes(max(0, size - 32)))
            else:
                f.write(bytes(size))
        n_files += 1
assert n_files > 0, "no git objects found to corrupt"
PY
set +e
G_OUT=$(PION_CACHE_DIR="$C6A" "$PIONC" build --offline --locked -o "$G6/g.bin" "$G6/app_a" 2>&1)
G_RC=$?
set -e
[ "$G_RC" != 0 ] || fail "g6 G: build over corrupt git objects succeeded: $G_OUT"
[ ! -e "$SPA.ro" ] && [ ! -e "$C6A/git/checkouts/$R6V1.ro" ] || fail "g6 G: corrupt objects sealed a checkout"
# H. GC anchors after a full-fetch fallback: the shallow OID fetch is refused,
#    so `refs/pion/keep/<rev>` is written for every locked rev; the batched
#    `cat-file --batch-check | update-ref --stdin` path is used, and when
#    `--batch-check` itself fails (`sh` has no pipefail) every rev still gets
#    its anchor through the single path instead of none.
mkdir -p "$G6/shim_nodepth" "$G6/shim_nobc"
cat > "$G6/shim_nodepth/git" <<SH
#!/bin/sh
echo "\$*" >> "$G6_GIT_LOG"
case " \$* " in *" --depth=1 "*) exit 128 ;; esac
exec "$REAL_GIT" "\$@"
SH
cat > "$G6/shim_nobc/git" <<SH
#!/bin/sh
echo "\$*" >> "$G6_GIT_LOG"
case " \$* " in
  *" --depth=1 "*) exit 128 ;;
  *" --batch-check="*) echo "fatal: injected --batch-check failure" >&2; exit 128 ;;
esac
exec "$REAL_GIT" "\$@"
SH
chmod +x "$G6/shim_nodepth/git" "$G6/shim_nobc/git"
mkdir -p "$G6/app_h/src"
cat > "$G6/app_h/pion.toml" <<TOML
[package]
name = "g6h"
version = "0.1.0"

[dependencies]
h1 = { package = "l6b", git = "$R6", tag = "g6-v1", subdir = "libs/l6b" }
h2 = { package = "l6b", git = "$R6", tag = "g6-v2", subdir = "libs/l6b" }
TOML
cat > "$G6/app_h/src/main.pion" <<'PION'
import "h1"
import "h2"
pub fn main(world : World) -> Int {
  io_println(world, (h1::l6b_val() + h2::l6b_val()).to_string())
  0
}
PION
PION_CACHE_DIR="$G6/cache_h0" "$PIONC" fetch "$G6/app_h" > /dev/null
grep -q "rev = \"$R6V1\"" "$G6/app_h/pion.lock" && grep -q "rev = \"$R6V2\"" "$G6/app_h/pion.lock" \
  || fail "g6 H: pion.lock does not pin both revs"
keep_ok() { # keep_ok <cache>: both locked revs are anchored
  for KR in "$R6V1" "$R6V2"; do
    "$REAL_GIT" --git-dir "$(echo "$1"/git/repos-v2/*.git)" show-ref --verify -q "refs/pion/keep/$KR" || return 1
  done
}
: > "$G6_GIT_LOG"
OUT=$(PATH="$G6/shim_nodepth:$PATH" PION_CACHE_DIR="$G6/cache_h1" "$PIONC" run --locked "$G6/app_h")
[ "$OUT" = "120" ] || fail "g6 H: expected 120, got $OUT"
keep_ok "$G6/cache_h1" || fail "g6 H: full-fetch fallback left a locked rev without refs/pion/keep"
grep -q 'update-ref --stdin' "$G6_GIT_LOG" || fail "g6 H: keep anchors did not use the batched update-ref"
! grep -q "update-ref refs/pion/keep/" "$G6_GIT_LOG" || fail "g6 H: batched keep anchors fell back to single runs"
: > "$G6_GIT_LOG"
OUT=$(PATH="$G6/shim_nobc:$PATH" PION_CACHE_DIR="$G6/cache_h2" "$PIONC" run --locked "$G6/app_h")
[ "$OUT" = "120" ] || fail "g6 H: expected 120 with --batch-check failing, got $OUT"
grep -q -- '--batch-check=' "$G6_GIT_LOG" || fail "g6 H: --batch-check was not exercised"
keep_ok "$G6/cache_h2" || fail "g6 H: a failing --batch-check silently skipped refs/pion/keep"

# I. A nested package (`libs/n6p` depends on `path = "child"`): the second
#    level is inside the first listing, so no second `ls-tree` and no
#    per-file `git show`: init + remote + fetch + rev-parse + ls-tree + 2 x
#    cat-file --batch + checkout = 8 git runs.
R6N="$G6/nest"
mkdir -p "$R6N/libs/n6p/src" "$R6N/libs/n6p/child/src"
cat > "$R6N/libs/n6p/pion.toml" <<'TOML'
[package]
name = "l6a"
version = "0.1.0"

[dependencies]
n6c = { path = "child" }
TOML
printf 'import "n6c"\npub fn l6a_val() -> Int { n6c::n6c_val() + 1 }\n' > "$R6N/libs/n6p/src/lib.pion"
printf '[package]\nname = "n6c"\nversion = "0.1.0"\n' > "$R6N/libs/n6p/child/pion.toml"
printf 'pub fn n6c_val() -> Int { 70 }\n' > "$R6N/libs/n6p/child/src/lib.pion"
$G -C "$R6N" init -q
$G -C "$R6N" add .
$G -C "$R6N" commit -q -m nest
$G -C "$R6N" tag n6-v1
R6NV=$(git -C "$R6N" rev-parse HEAD)
g6_app "$G6/app_i" "git = \"$R6N\", tag = \"n6-v1\", subdir = \"libs/n6p\""
git_runs env PION_CACHE_DIR="$G6/cache_i" "$PIONC" build -o "$G6/i.bin" "$G6/app_i"
[ "$("$G6/i.bin")" = "71" ] || fail "g6 I: expected 71"
! grep -q ' show ' "$G6_GIT_LOG" || fail "g6 I: nested package fell back to git show: $(cat "$G6_GIT_LOG")"
[ "$(grep -c ' ls-tree ' "$G6_GIT_LOG")" = 1 ] || fail "g6 I: nested package listed twice: $(cat "$G6_GIT_LOG")"
[ "$G6_N" -le 8 ] || fail "g6 I: nested sparse resolve ran $G6_N git processes (budget 8): $(cat "$G6_GIT_LOG")"
[ -f "$G6/cache_i/git/sparse/$R6NV/libs/n6p/child/pion.toml" ] || fail "g6 I: nested package missing from the sparse checkout"

# J. A SHA-256 registry index with 512 entries read under a 512 KiB stack
#    limit (128 KiB for arguments and environment together) with 112 KiB of
#    inherited environment: the oid list is git's stdin from a private file,
#    so the command line stays O(1) and nothing can hit `E2BIG`.
R6R="$G6/reg256"
mkdir -p "$R6R/index"
J=1
while [ "$J" -le 512 ]; do
  printf 'version = "0.1.0"\ngit = "https://example.invalid/r%s"\ntag = "v1"\n' "$J" > "$R6R/index/r6p$J.toml"
  J=$((J + 1))
done
$G init -q --object-format=sha256 "$R6R"
$G -C "$R6R" add .
$G -C "$R6R" commit -q -m reg
G6_BIG_ENV=$(python3 -S -c 'print("x" * (112 * 1024))')
J_OUT=$( (ulimit -s 512 && G6_BIG_ENV="$G6_BIG_ENV" PION_CACHE_DIR="$G6/cache_j" "$PIONC" search --json --registry "$R6R" r6p511) )
jcheck "$J_OUT" 'd["count"] == 1 and d["packages"][0]["name"] == "r6p511" and d["format"] == "index"' "g6 J: 512-entry SHA-256 index, 512 KiB stack, 112 KiB environment"

# K. Inherited `GIT_{LITERAL,NOGLOB,GLOB,ICASE}_PATHSPECS=1`: every path pionc
#    hands git stays a literal path (pionc runs git with literal pathspecs and
#    drops the glob / icase modes git refuses next to them), for the registry
#    listing and for a sparse dependency whose directory holds glob
#    characters (`pkgs/g*x`, with a `pkgs/gYx` decoy a glob would also match).
R6K="$G6/globrepo"
mkdir -p "$R6K/pkgs/g*x/src" "$R6K/pkgs/gYx/src"
printf '[package]\nname = "l6a"\nversion = "0.1.0"\n' > "$R6K/pkgs/g*x/pion.toml"
printf 'pub fn l6a_val() -> Int { 80 }\n' > "$R6K/pkgs/g*x/src/lib.pion"
printf '[package]\nname = "decoy"\nversion = "0.1.0"\n' > "$R6K/pkgs/gYx/pion.toml"
printf 'pub fn d() -> Int { 0 }\n' > "$R6K/pkgs/gYx/src/lib.pion"
$G -C "$R6K" init -q
$G -C "$R6K" add .
$G -C "$R6K" commit -q -m glob
$G -C "$R6K" tag k1
R6KV=$(git -C "$R6K" rev-parse HEAD)
g6_app "$G6/app_k" "git = \"$R6K\", tag = \"k1\", subdir = \"pkgs/g*x\""
for KL in NONE LITERAL NOGLOB GLOB ICASE; do
  if [ "$KL" = NONE ]; then
    KENV="GIT_K_UNUSED=1"
  else
    KENV="GIT_${KL}_PATHSPECS=1"
  fi
  K_OUT=$(env -u GIT_LITERAL_PATHSPECS -u GIT_NOGLOB_PATHSPECS -u GIT_GLOB_PATHSPECS -u GIT_ICASE_PATHSPECS \
    "$KENV" PION_CACHE_DIR="$G6/cache_j" "$PIONC" search --json --offline --registry "$R6R" r6p7)
  jcheck "$K_OUT" 'd["count"] >= 1 and "r6p7" in names' "g6 K ($KENV): offline registry search"
  OUT=$(env -u GIT_LITERAL_PATHSPECS -u GIT_NOGLOB_PATHSPECS -u GIT_GLOB_PATHSPECS -u GIT_ICASE_PATHSPECS \
    "$KENV" PION_CACHE_DIR="$G6/cache_k$KL" "$PIONC" run "$G6/app_k")
  [ "$OUT" = "80" ] || fail "g6 K ($KENV): expected 80, got $OUT"
  KSP="$G6/cache_k$KL/git/sparse/$R6KV"
  [ -f "$KSP/pkgs/g*x/pion.toml" ] || fail "g6 K ($KENV): glob-named package missing from the sparse checkout"
  [ ! -e "$KSP/pkgs/gYx" ] || fail "g6 K ($KENV): a glob pathspec leaked the decoy pkgs/gYx"
  [ ! -e "$G6/cache_k$KL/git/checkouts/$R6KV" ] || fail "g6 K ($KENV): glob-named package fell back to a full checkout"
done

# L. The registry listing reads `catalog.json` and the direct children of
#    `index/` only: 500 unrelated files under `index/archive/demo/` are neither
#    listed nor able to break the index.
R6L="$G6/regdeep"
mkdir -p "$R6L/index/archive/demo"
printf 'version = "0.1.0"\ngit = "https://example.invalid/l6p"\ntag = "v1"\n' > "$R6L/index/l6p.toml"
J=1
while [ "$J" -le 500 ]; do
  printf 'archived %s\n' "$J" > "$R6L/index/archive/demo/f$J.txt"
  J=$((J + 1))
done
$G -C "$R6L" init -q
$G -C "$R6L" add .
$G -C "$R6L" commit -q -m deep
mkdir -p "$G6/shim_bytes"
cat > "$G6/shim_bytes/git" <<SH
#!/bin/sh
case " \$* " in
  *" ls-tree "*)
    t=\$(mktemp) || exit 125
    "$REAL_GIT" "\$@" > "\$t"; rc=\$?
    echo "LSBYTES \$(wc -c < "\$t" | tr -d ' ')" >> "$G6_GIT_LOG"
    cat "\$t"; rm -f "\$t"; exit \$rc ;;
esac
exec "$REAL_GIT" "\$@"
SH
chmod +x "$G6/shim_bytes/git"
: > "$G6_GIT_LOG"
L_OUT=$(PATH="$G6/shim_bytes:$PATH" PION_CACHE_DIR="$G6/cache_l" "$PIONC" search --json --registry "$R6L" l6p)
jcheck "$L_OUT" 'names == ["l6p"] and d["format"] == "index"' "g6 L: index/ with an unrelated nested archive"
L_MAX=$(sed -n 's/^LSBYTES //p' "$G6_GIT_LOG" | sort -n | tail -1)
[ -n "$L_MAX" ] && [ "$L_MAX" -lt 2048 ] || fail "g6 L: registry listing read $L_MAX bytes (nested index/archive must not be listed)"
echo "git dep planning (9-run cold sparse budget, 0-run warm, symlinked ancestor/manifest/level-2 fallback, missing subdir, concurrent pin, corrupt objects fail closed, keep anchors after full fetch incl. failing --batch-check, nested package 8 runs, 512-entry SHA-256 index under 512 KiB stack + 112 KiB env, GIT_{LITERAL,NOGLOB,GLOB,ICASE}_PATHSPECS=1 + glob-named dirs, non-recursive index/ listing) -> OK"
) > "$W/group6.log" 2>&1 &
GROUP_PIDS="$GROUP_PIDS $!"

GROUP_N=0
GROUP_RC=0
for P in $GROUP_PIDS; do
  GROUP_N=$((GROUP_N + 1))
  wait "$P" || { GROUP_RC=1; echo "FAIL: pkg_cli group $GROUP_N" >&2; }
  cat "$W/group$GROUP_N.log"
done
GROUP_PIDS=""
[ "$GROUP_RC" = 0 ]

# --- zero bytes in the source tree --------------------------------------------
TREE_AFTER=$(tree_state)
[ "$TREE_BEFORE" = "$TREE_AFTER" ] || fail "source tree changed: $TREE_AFTER"
echo "pkg_cli e2e: OK (registry add v1 -> update v2, path/git add, idempotent, errors restore files, search catalog/index/offline/TTL/stale/priority, 0 B in tree)"
