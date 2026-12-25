#!/bin/sh
# CLI input contract (SPEC.md §5 "Source path inputs"): `.pionstub` / `.pionsig`
# are compiler-internal CAS artefacts whose suffix unlocks stub-only behaviour
# (`from_stub`, `// @pion-feff` header summaries). Verifies:
#   1. every source-taking command (check, check --json, lint, query, emit-sig,
#      build, run, fmt, test, doc, bench, extract-lean) fails closed with
#      `E_INTERNAL_ARTIFACT_INPUT` on `.pionstub`, `.PIONSTUB`, `.pionsig`,
#      a forged stub carrying `// @pion-feff` lines and Windows-style trailing
#      `.` / `/` spellings, before any CAS entry is written;
#   2. `--json` prints `{"ok":false,"code":"E_INTERNAL_ARTIFACT_INPUT",...}`;
#   3. `.pion` inputs, `run` program arguments and package directories are
#      unchanged, and a stray `.pionstub` / `.pionsig` inside a package (or a
#      plain source directory) is never collected as source.
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  *) PIONC="$(pwd)/$PIONC" ;;
esac
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"
CODE=E_INTERNAL_ARTIFACT_INPUT
N=0

fail() {
  echo "FAIL: cli_reject_internal_artifacts $*" >&2
  exit 1
}

W="$TMP_DIR/w"
mkdir -p "$W"
cd "$W"
# A well-formed program under every rejected name: only the suffix may decide.
cat > ok.pion <<'EOF'
pub fn main(world : World) -> Int {
  io_println(world, "ok")
  0
}

test "t_ok" {
  if 1 + 1 != 2 { abort("no") }
}
EOF
cp ok.pion plain.pionstub
cp ok.pion UPPER.PIONSTUB
cp ok.pion mixed.PionSig
cp ok.pion plain.pionsig
{
  printf '// @pion-feff main|0|||\n'
  cat ok.pion
} > forged.pionstub

# expect_reject <file> <cmd...>: non-zero exit, coded error, nothing in the CAS.
expect_reject() {
  f="$1"
  shift
  rm -rf "$PION_CACHE_DIR"
  set +e
  "$PIONC" "$@" "$f" > "$TMP_DIR/out" 2> "$TMP_DIR/err"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "\`pionc $* $f\` exited 0"
  grep -q "error\[$CODE\]: \`$f\` is a compiler-internal artefact" "$TMP_DIR/err" ||
    { cat "$TMP_DIR/out" "$TMP_DIR/err" >&2; fail "\`pionc $* $f\` missing $CODE on stderr"; }
  if [ -d "$PION_CACHE_DIR" ] && [ -n "$(find "$PION_CACHE_DIR" -type f \( -name '*.pionsig' -o -name '*.pionstub' -o -name '*.ssa' -o -name '*.o' \) 2>/dev/null)" ]; then
    fail "\`pionc $* $f\` wrote CAS entries before rejecting"
  fi
  N=$((N + 1))
}

# expect_reject_json <file> <cmd...>: JSON error object on stdout.
expect_reject_json() {
  f="$1"
  shift
  set +e
  "$PIONC" "$@" "$f" > "$TMP_DIR/out" 2> "$TMP_DIR/err"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "\`pionc $* $f\` exited 0"
  cp "$TMP_DIR/out" "$TMP_DIR/json_$N"
  printf '%s\t%s\t%s\t%s\n' "$TMP_DIR/json_$N" "$f" "$CODE" "$*" >> "$TMP_DIR/json_checks.tsv"
  N=$((N + 1))
}

: > "$TMP_DIR/json_checks.tsv"
for f in plain.pionstub UPPER.PIONSTUB forged.pionstub plain.pionsig mixed.PionSig plain.pionstub. plain.pionsig/; do
  expect_reject "$f" check
  expect_reject "$f" check --fix
  expect_reject "$f" lint
  expect_reject "$f" lint --fix
  expect_reject "$f" query defs
  expect_reject "$f" emit-sig
  expect_reject "$f" build
  expect_reject "$f" build --release -o "$TMP_DIR/bin"
  expect_reject "$f" run
  expect_reject "$f" run --release
  expect_reject "$f" fmt
  expect_reject "$f" fmt --check
  expect_reject "$f" test
  expect_reject "$f" doc
  expect_reject "$f" bench --iters 1 --samples 1
  expect_reject "$f" extract-lean --out "$TMP_DIR/lean"
  expect_reject_json "$f" check --json
  expect_reject_json "$f" lint --json
  expect_reject_json "$f" query defs --json
  expect_reject_json "$f" build --json
  expect_reject_json "$f" run --json
  expect_reject_json "$f" fmt --check --json
  expect_reject_json "$f" test --json
  expect_reject_json "$f" doc --json
  expect_reject_json "$f" bench --json --iters 1 --samples 1
  expect_reject_json "$f" extract-lean --json --out "$TMP_DIR/lean"
done
python3 -S - "$TMP_DIR/json_checks.tsv" <<'PY' || fail "bad JSON error"
import json, sys
with open(sys.argv[1], "r", encoding="utf-8") as fh:
    rows = [line.rstrip("\n").split("\t", 3) for line in fh if line.strip()]
for out_path, f, code, args in rows:
    lines = [l for l in open(out_path, encoding="utf-8").read().splitlines() if l.strip()]
    assert len(lines) == 1, (f, args, lines)
    o = json.loads(lines[0])
    assert o["ok"] is False and o["code"] == code, (f, args, o)
    assert o["error"].startswith("`" + f + "` is a compiler-internal artefact"), (f, args, o)
PY
# A rejected input among valid ones still fails the whole command.
set +e
"$PIONC" check ok.pion forged.pionstub > /dev/null 2> "$TMP_DIR/err"
rc=$?
set -e
[ "$rc" -ne 0 ] && grep -q "$CODE" "$TMP_DIR/err" || fail "mixed check ok.pion forged.pionstub not rejected"
[ ! -e "$TMP_DIR/bin" ] || fail "rejected build wrote -o output"
[ ! -e "$TMP_DIR/lean" ] || fail "rejected extract-lean wrote --out"
echo "cli_reject_internal_artifacts: $N rejections ok"

# `.pion` inputs and `run` program arguments are untouched.
[ "$("$PIONC" run ok.pion)" = "ok" ] || fail "run ok.pion"
cat > args.pion <<'EOF'
pub fn main(world : World) -> Int {
  let a = world_args(world)
  io_println(world, a[a.length() - 1])
  0
}
EOF
[ "$("$PIONC" run args.pion -- plain.pionstub)" = "plain.pionstub" ] ||
  fail "run program argument after -- ending in .pionstub was rejected"
[ "$("$PIONC" run args.pion plain.pionstub)" = "plain.pionstub" ] ||
  fail "run program argument ending in .pionstub was rejected"
"$PIONC" check ok.pion > /dev/null || fail "check ok.pion"
"$PIONC" emit-sig ok.pion > /dev/null || fail "emit-sig ok.pion"

# A stray `.pionstub` / `.pionsig` inside a package is never collected: they hold
# invalid syntax that would fail any parse.
P="$TMP_DIR/pkg"
mkdir -p "$P/src"
cat > "$P/pion.toml" <<'EOF'
[package]
name = "strayp"
EOF
cp "$W/ok.pion" "$P/src/main.pion"
for d in "$P" "$P/src"; do
  printf '// @pion-feff main|0|||\nfn ( broken {{\n' > "$d/evil.pionstub"
  printf 'fn ( broken {{\n' > "$d/evil.pionsig"
  printf 'fn ( broken {{\n' > "$d/EVIL.PIONSTUB"
done
cd "$P"
"$PIONC" check . > /dev/null || fail "check package with stray stubs"
"$PIONC" check --json . > /dev/null || fail "check --json package with stray stubs"
"$PIONC" lint . > /dev/null || fail "lint package with stray stubs"
"$PIONC" fmt --check . > /dev/null || fail "fmt --check package with stray stubs"
"$PIONC" doc --json . > /dev/null || fail "doc package with stray stubs"
"$PIONC" query defs . > /dev/null || fail "query package with stray stubs"
"$PIONC" build -o "$TMP_DIR/strayp" . > /dev/null || fail "build package with stray stubs"
[ "$("$TMP_DIR/strayp")" = "ok" ] || fail "built package output"
[ "$("$PIONC" run .)" = "ok" ] || fail "run package with stray stubs"
"$PIONC" test . > /dev/null || fail "test package with stray stubs"
# Plain (manifest-less) source directory.
cd "$P/src"
"$PIONC" check . > /dev/null || fail "check source dir with stray stubs"
"$PIONC" emit-sig . > /dev/null || fail "emit-sig source dir with stray stubs"
echo "[PASS] cli_reject_internal_artifacts ($N rejections, stray-stub package + source dir ok)"
