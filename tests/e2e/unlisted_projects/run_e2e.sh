#!/bin/sh
# E2E: `unlisted_projects` of `pionc check|lint|test --workspace` (SPEC.md §5.1).
# Verifies:
#   1. A tracked `pion.toml` below the workspace that is not a member is named, in
#      the JSON field and in one stderr line without `--json`; exit code, `ok` and
#      the rest of the output are those of a run without it. The three commands
#      name the same ones; without `--workspace` none does.
#   2. Not named: members (by path, by glob, through a link), a member left out by
#      `--exclude`, a package loaded as a path dependency, projects git ignores or
#      does not track, a deleted one, and what is below another `[workspace]` root.
#   3. At most 20 are named in JSON and 3 in the note; the count is the full one.
#   4. The index of a linked worktree, of versions 3 and 4, of a SHA-256
#      repository and of a workspace in a subdirectory is read; a split index and
#      a directory outside git give no field.
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*|[A-Za-z]:/*) ;;
  *) PIONC="$(pwd)/$PIONC" ;;
esac
TMP="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$TMP"' EXIT
export PION_CACHE_DIR="$TMP/cas" PION_REGISTRY=off
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE || true
mkdir -p "$PION_CACHE_DIR"

fail() { echo "FAIL: $*" >&2; exit 1; }
# run <want rc> <cmd...>: stdout into $OUT, stderr into $ERR.
run() {
  want=$1
  shift
  set +e
  OUT=$("$@" 2>"$TMP/err")
  ec=$?
  set -e
  ERR=$(cat "$TMP/err")
  [ "$ec" = "$want" ] || fail "exit $ec (want $want): $* -> $OUT $ERR"
}
# pkg <dir> <name> [extra manifest lines]
pkg() {
  mkdir -p "$1"
  printf '[package]\nname = "%s"\n%b' "$2" "${3:-}" > "$1/pion.toml"
  printf 'pub fn one() -> Int {\n  1\n}\n' > "$1/lib.pion"
  printf 'test "one" {\n  debug_assert(one() == 1)\n}\n' > "$1/lib_test.pion"
}
# field <workspace> <count> <dir>...: the JSON field.
field() {
  f=",\"unlisted_projects\":[{\"workspace\":\"$1\",\"count\":$2,\"dirs\":["
  shift 2
  s=""
  for d in "$@"; do
    f="$f$s\"$d\""
    s=","
  done
  printf '%s]}]' "$f"
}

R="$TMP/r"
W="$R/ws"
mkdir -p "$W"
printf '[workspace]\nmembers = ["app", "libs/*", "linked"]\n' > "$W/pion.toml"
pkg "$W/app" app '\n[dependencies]\nused = { path = "../used" }\n'
pkg "$W/libs/a" a
pkg "$W/libs/b" b
pkg "$W/used" used
pkg "$W/real" real
ln -s real "$W/linked"
pkg "$W/app/tools/gen" gen
pkg "$W/demo" demo
printf 'pub fn bad() -> Int {\n  "x"\n}\n' >> "$W/demo/lib.pion"
pkg "$W/other/x" x
printf '[workspace]\nmembers = ["x"]\n' > "$W/other/pion.toml"
pkg "$W/gone" gone
pkg "$W/ignored/i" i
pkg "$W/new" new
pkg "$R/outside" outside
printf 'ignored/\n' > "$W/.gitignore"
git -c init.defaultBranch=main init -q "$R"
git -C "$R" add -A
git -C "$R" rm -q --cached ws/new/pion.toml
rm "$W/gone/pion.toml"
WANT=$(field "$W" 3 app/tools/gen demo other)
cd "$W"

# 1, 2.
run 0 "$PIONC" check --workspace --json
[ "$OUT" = "{\"ok\":true,\"diagnostics\":[],\"unchecked_test_files\":5$WANT}" ] || fail "check --json: $OUT"
[ -z "$ERR" ] || fail "check --json prints a note: $ERR"
run 0 "$PIONC" check --workspace
[ "$OUT" = "{\"ok\":true,\"diagnostics\":[],\"unchecked_test_files\":5$WANT}" ] || fail "check: $OUT"
NOTE="--workspace\` did not cover 3 project(s) below $W that are not members: app/tools/gen, demo, other"
[ "$(printf '%s\n' "$ERR" | grep -c 'not members')" = 1 ] || fail "check note: $ERR"
case "$ERR" in *"note: \`pionc check $NOTE"*) ;; *) fail "check note: $ERR" ;; esac
run 0 "$PIONC" check --workspace --exclude b --json
case "$OUT" in *"$WANT}") ;; *) fail "check --exclude: $OUT" ;; esac
(cd app && "$PIONC" check --workspace --json) > "$TMP/member"
case "$(cat "$TMP/member")" in *"$WANT}") ;; *) fail "check from a member: $(cat "$TMP/member")" ;; esac
run 0 "$PIONC" lint --workspace --json
[ "$OUT" = "{\"ok\":true,\"diagnostics\":[]$WANT}" ] || fail "lint --json: $OUT"
[ -z "$ERR" ] || fail "lint --json prints a note: $ERR"
run 0 "$PIONC" lint --workspace
[ "$ERR" = "note: \`pionc lint $NOTE" ] || fail "lint note: $ERR"
run 0 "$PIONC" test --workspace --json
case "$OUT" in '{"ok":true,"total":4,'*"$WANT}") ;; *) fail "test --json: $OUT" ;; esac
[ -z "$ERR" ] || fail "test --json prints a note: $ERR"
run 0 "$PIONC" test --workspace
case "$ERR" in *"note: \`pionc test $NOTE"*) ;; *) fail "test note: $ERR" ;; esac
run 0 "$PIONC" test --workspace --no-run --json
case "$OUT" in *"$WANT}") ;; *) fail "test --no-run --json: $OUT" ;; esac
run 0 "$PIONC" test --workspace --json --write-reach "$TMP/reach.json"
case "$OUT" in *"$WANT,\"reach_snapshot\":{\"written\":true}}") ;; *) fail "test --write-reach: $OUT" ;; esac
for c in check lint test; do
  run 0 "$PIONC" $c --json
  case "$OUT$ERR" in *unlisted*|*"not members"*) fail "$c without --workspace: $OUT $ERR" ;; esac
done
# A failing run keeps its exit code and names them too.
cp libs/a/lib.pion "$TMP/a.pion"
printf 'pub fn bad() -> Int {\n  "x"\n}\n' >> libs/a/lib.pion
run 1 "$PIONC" check --workspace --json
case "$OUT" in '{"ok":false,'*"$WANT}") ;; *) fail "failing check: $OUT" ;; esac
cp "$TMP/a.pion" libs/a/lib.pion

# 4. Every index form names the same ones.
same() {
  run 0 "$PIONC" check --workspace --json
  case "$OUT" in *"$WANT}") ;; *) fail "$1: $OUT" ;; esac
}
git -C "$R" update-index --index-version 4
same "index version 4"
git -C "$R" update-index --index-version 2
git -C "$R" update-index --skip-worktree ws/used/lib.pion
[ "$(od -An -tu1 -j7 -N1 "$R/.git/index" | tr -d ' ')" = 3 ] || fail "no version 3 index"
same "index version 3"
git -C "$R" update-index --no-skip-worktree ws/used/lib.pion
git -C "$R" update-index --split-index
run 0 "$PIONC" check --workspace --json
[ "$OUT" = '{"ok":true,"diagnostics":[],"unchecked_test_files":5}' ] || fail "split index: $OUT"
git -C "$R" update-index --no-split-index
git -C "$R" -c user.name=t -c user.email=t@example.com commit -q -m x
git -C "$R" worktree add -q --detach "$TMP/wt" HEAD
cd "$TMP/wt/ws"
run 0 "$PIONC" check --workspace --json
case "$OUT" in *"$(field "$TMP/wt/ws" 4 app/tools/gen demo gone other)}") ;; *) fail "linked worktree: $OUT" ;; esac

# 3, and a SHA-256 repository whose root is the workspace.
S="$TMP/s"
pkg "$S/m" m
printf '[workspace]\nmembers = ["m"]\n' > "$S/pion.toml"
SHOWN=""
for i in 01 02 03 04 05 06 07 08 09 10 11 12 13 14 15 16 17 18 19 20 21 22; do
  pkg "$S/p$i" "p$i"
  [ "$i" -gt 20 ] || SHOWN="$SHOWN p$i"
done
cd "$S"
run 0 "$PIONC" check --workspace --json
[ "$OUT" = '{"ok":true,"diagnostics":[],"unchecked_test_files":1}' ] || fail "outside git: $OUT"
git init -q --object-format=sha256 "$S"
git -C "$S" add -A
run 0 "$PIONC" check --workspace
# shellcheck disable=SC2086
case "$OUT" in *"$(field "$S" 22 $SHOWN)}") ;; *) fail "SHA-256, 22 projects: $OUT" ;; esac
case "$ERR" in *"members: p01, p02, p03 ... (+19 more)") ;; *) fail "long note: $ERR" ;; esac

echo "[PASS] unlisted_projects"
