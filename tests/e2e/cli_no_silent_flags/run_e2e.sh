#!/bin/sh
# E2E: options a command would ignore are refused, not swallowed (SPEC.md §5).
#   1. `pionc query deps|defs|callers` refuse `--include-tests` and `--package`, and
#      `pionc query analyze` accepts `--include-tests` while refusing `--package`
#      (only `query types` takes `--package`), as text and as JSON (`--json`), exit 1.
#   2. `pionc check --server` refuses `--fix`, `--jobs` and `--json`.
#   3. `pionc test` refuses `--isolate` with `--no-run`.
#   The commands without the refused option still work.
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*|[A-Za-z]:/*) ;;
  *) PIONC="$(pwd)/$PIONC" ;;
esac
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export PION_CACHE_DIR="$TMP/cas"
export PION_REGISTRY=off

fail() { echo "FAIL: $*" >&2; exit 1; }
# refused <expected stderr/stdout text> <cmd...>: exit 1 and the text in the output.
refused() {
  want=$1
  shift
  set +e
  out=$("$@" </dev/null 2>&1)
  ec=$?
  set -e
  [ "$ec" = 1 ] || fail "exit $ec (want 1): $* -> $out"
  case "$out" in *"$want"*) ;; *) fail "expected \`$want\` from: $* -> $out" ;; esac
}

P="$TMP/p"
mkdir -p "$P"
printf '[package]\nname = "p"\n' > "$P/pion.toml"
printf 'pub fn one() -> Int {\n  1\n}\n\npub fn two() -> Int {\n  one() + one()\n}\n' > "$P/lib.pion"
printf 'test "one" {\n  debug_assert(one() == 1)\n}\n' > "$P/lib_test.pion"
cd "$P"

# 1. query
for k in deps defs callers; do
  refused "--include-tests applies to \`pionc query types\` and \`pionc query analyze\` only, not \`pionc query $k\`" "$PIONC" query "$k" --include-tests .
  refused "--package applies to \`pionc query types\` only, not \`pionc query $k\`" "$PIONC" query "$k" --package p .
  refused '{"ok":false,"error":"--package applies to' "$PIONC" query "$k" --json -p p .
done
refused "--package applies to \`pionc query types\` only, not \`pionc query analyze\`" "$PIONC" query analyze --package p .
refused '{"ok":false,"error":"--package applies to' "$PIONC" query analyze --json -p p .
"$PIONC" query analyze --include-tests --json . | python3 -S -c '
import json, sys
d = json.load(sys.stdin)
assert [(t["name"], t["kind"]) for t in d["tests"]] == [("one", "test")], d["tests"]
' || fail "query analyze takes --include-tests"
"$PIONC" query analyze --json . | python3 -S -c '
import json, sys
d = json.load(sys.stdin)
assert d["tests"] == [], d["tests"]
' || fail "query analyze without --include-tests lists no test"
"$PIONC" query defs --json . | grep -q '"one"' || fail "query defs without the options"
"$PIONC" query types --json --include-tests --package p . > /dev/null || fail "query types takes them"

# 2. check --server
for o in --fix "--jobs 2" --json; do
  # shellcheck disable=SC2086
  refused "does not take ${o%% *}" "$PIONC" check --server $o .
done

# 3. test
refused "--isolate and --no-run are mutually exclusive" "$PIONC" test --no-run --isolate .
refused '"ok":false' "$PIONC" test --json --isolate --no-run .
"$PIONC" test --isolate . > /dev/null || fail "test --isolate alone"
"$PIONC" test --no-run . > /dev/null || fail "test --no-run alone"

# Missing paths keep their original prefix. Only suggest flags the command takes.
refused "path does not exist: -j (hint: unknown option '-j'; use '--jobs <n>'" "$PIONC" build -j 3 -o app
refused "path does not exist: --check (hint: unknown option '--check'; use 'pionc check' to type-check without building)" "$PIONC" build --check
refused "use 'pionc check' to type-check without building" "$PIONC" build --json --check
refused "path does not exist: --bogus-flag (hint: '--bogus-flag' looks like an unknown option; run 'pionc build --help'" "$PIONC" build --bogus-flag
refused "path does not exist: hostapi (hint: '--only-pkg' takes no value" "$PIONC" test --only-pkg hostapi
case "$out" in *"--package hostapi"*) ;; *) fail "missing package selector: $out" ;; esac
refused "use '--jobs <n>'" "$PIONC" fmt -j4
for cmd in test check bench; do
  refused "use '--jobs <n>'" "$PIONC" "$cmd" --json -j4
done
refused "pionc check --help" "$PIONC" check -junk
refused "pionc run --help" "$PIONC" run -j
refused "path does not exist: nope.pion" "$PIONC" build nope.pion
[ "$out" = "path does not exist: nope.pion" ] || fail "unexpected build error: $out"
refused "path does not exist: hostapi" "$PIONC" test --no-deps hostapi
case "$out" in *"hint:"*) fail "unexpected hint: $out" ;; esac
refused "path does not exist: packages/hostapi" "$PIONC" test --only-pkg packages/hostapi
case "$out" in *"hint:"*) fail "unexpected hint: $out" ;; esac

# A package directory alongside a mistaken selector reaches the mixed-target error.
mixed="cannot mix pion.toml package directories with bare .pion files"
hint=" (hint: '--only-pkg' takes no value and disables testing dependencies; use '--package sync' / '-p sync' to select a workspace package)"
refused "$mixed" "$PIONC" test --only-pkg sync .
case "$out" in *"$hint") ;; *) fail "missing selector hint: $out" ;; esac
message=${out#error: }
refused "$mixed" "$PIONC" test --json --only-pkg sync .
printf '%s' "$out" | python3 -S -c '
import json, sys
d = json.load(sys.stdin)
assert d["ok"] is False and d["error"] == sys.argv[1], d
' "$message"
refused "$hint" "$PIONC" test --only-pkg a.pion b.pion c.pion d.pion sync .
refused "$mixed" "$PIONC" test --no-deps sync .
case "$out" in *"hint:"*) fail "unexpected hint: $out" ;; esac
touch existing existing.pion
for path in packages/sync missing.pion existing.pion existing; do
  refused "$mixed" "$PIONC" test --only-pkg "$path" .
  case "$out" in *"hint:"*) fail "unexpected hint: $out" ;; esac
done

echo "PASS: cli_no_silent_flags"
