#!/bin/sh
# The CLI examples' end-to-end tests: examples/relman (with its pure core,
# packages/relcore) and examples/cli-guide, the tests behind
# docs/cli-guide.md. Each runs the executable its package builds
# (`[test] build_bin = true`) through std/cmdtest; network tests talk to
# servers the tests start on 127.0.0.1, children get their own process group
# (std/cmdtest) or session (proc::pty_spawn). First, the code blocks of
# docs/cli-guide.md are checked against the marked regions of the code they
# copy (scripts/guide-snippets.py).
#
# Registry packages (cli, ansi, path, toml, ...) come from GitHub
# (AFK-surf/pion-packages, the commits pinned in the examples' pion.lock)
# into PION_CACHE_DIR, which CI starts empty: the only e2e that reaches the
# network. They are fetched first (`pionc fetch --locked`, up to 3 tries);
# the tests then run `--locked --offline`, so a failure after a successful
# fetch is a real one. When GitHub cannot be reached (connection refused,
# host not resolved, timeout, HTTP 429 / 5xx) after 3 tries, this suite
# ends SKIPPED with a warning; any other fetch failure (a missing commit or
# tag, a lock that does not match, ...) fails it.
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
pionc=${1:-"$root/out/pionc2"}

# unreachable <git error text>: exit 0 when the text says the network or the
# server is out of reach for now (worth skipping), 1 otherwise (a failure).
unreachable() {
  printf '%s\n' "$1" | grep -Eiq \
    "failed to connect|couldn't connect|could not connect|connection refused|could not resolve host|couldn't resolve host|temporary failure in name resolution|name or service not known|timed out|connection reset|the requested url returned error: (429|5[0-9][0-9])|http/[0-9.]+ (429|5[0-9][0-9])"
}

# The classification against fixed texts first, so a change to it that
# skips what must fail (or the reverse) stops here.
unreachable_selftest() {
  for t in \
    "fatal: unable to access 'https://github.com/AFK-surf/pion-packages.git/': Failed to connect to 127.0.0.1 port 9 after 0 ms: Couldn't connect to server" \
    "fatal: unable to access 'https://github.com/AFK-surf/pion-packages.git/': Could not resolve host: github.com" \
    "fatal: unable to access 'https://github.com/AFK-surf/pion-packages.git/': Connection timed out after 300000 milliseconds" \
    "fatal: unable to access 'https://github.com/AFK-surf/pion-packages.git/': The requested URL returned error: 503" \
    "fatal: unable to access 'https://github.com/AFK-surf/pion-packages.git/': The requested URL returned error: 429"; do
    unreachable "$t" || { echo "FAIL: cli_examples: not taken for unreachable: $t" >&2; exit 1; }
  done
  for t in \
    "fatal: couldn't find remote ref 0123456789abcdef0123456789abcdef01234567" \
    "fatal: unable to access 'https://github.com/AFK-surf/pion-packages.git/': The requested URL returned error: 404" \
    "error: pion.lock does not match pion.toml: run pionc fetch" \
    "fatal: repository 'https://github.com/AFK-surf/no-such.git/' not found" \
    "something else went wrong"; do
    if unreachable "$t"; then echo "FAIL: cli_examples: taken for unreachable: $t" >&2; exit 1; fi
  done
}
unreachable_selftest

# fetch_all: `pionc fetch --locked` for both examples, up to 3 tries with a
# 2 s and a 4 s pause while GitHub cannot be reached; prints the seconds it took. On failure the last error
# text is in $fetch_err.
fetch_all() {
  err_file=$(mktemp)
  t0=$(date +%s)
  n=0
  while :; do
    n=$((n + 1))
    if "$pionc" fetch --locked "$root/examples/relman" > /dev/null 2> "$err_file" &&
      "$pionc" fetch --locked "$root/examples/cli-guide" > /dev/null 2>> "$err_file" &&
      "$pionc" fetch --locked "$root/benchmarks/cli_rosetta/pion_argp" > /dev/null 2>> "$err_file" &&
      "$pionc" fetch --locked "$root/benchmarks/cli_rosetta/pion_lex" > /dev/null 2>> "$err_file" &&
      "$pionc" fetch --locked "$root/benchmarks/cli_rosetta/pion_small" > /dev/null 2>> "$err_file" &&
      "$pionc" fetch --locked "$root/benchmarks/cli_rosetta/ref/pion_args" > /dev/null 2>> "$err_file"; then
      echo "[SUMMARY] cli_examples fetch: $(( $(date +%s) - t0 ))s ($n tr$( [ "$n" = 1 ] && echo y || echo ies))"
      rm -f "$err_file"
      return 0
    fi
    # Only a failure to reach GitHub is worth another try.
    { [ "$n" -ge 3 ] || ! unreachable "$(cat "$err_file")"; } && break
    sleep $((n * 2))
  done
  fetch_err=$(cat "$err_file")
  rm -f "$err_file"
  echo "[SUMMARY] cli_examples fetch: $(( $(date +%s) - t0 ))s, failed ($n tr$( [ "$n" = 1 ] && echo y || echo ies))"
  return 1
}

# The offline checks of the guide's code blocks and of benchmarks/cli_rosetta
# are tests/e2e/cli_guide_snippets (the per-PR Linux E2E list); this suite needs
# GitHub and runs once a day (.github/workflows/ecosystem-online.yml).

fetch_err=""
if ! fetch_all; then
  first=$(printf '%s\n' "$fetch_err" | grep -v '^[[:space:]]*$' | head -1)
  if unreachable "$fetch_err"; then
    echo "::warning title=cli_examples skipped::registry packages could not be fetched from GitHub: $first"
    echo "[SUMMARY] SKIPPED: cli examples (registry packages could not be fetched from GitHub: $first)"
    exit 0
  fi
  echo "FAIL: cli_examples: fetching the registry packages failed:" >&2
  printf '%s\n' "$fetch_err" >&2
  exit 1
fi
"$pionc" test --locked --offline --deps "$root/examples/relman"
"$pionc" test --locked --offline "$root/examples/cli-guide"
python3 -S - "$pionc" "$root" <<'PYEOF'
import json, os, subprocess, sys
pionc, root = sys.argv[1], sys.argv[2]
NEW_RULES = {
    "L_BOOL_COMPARISON", "L_DOUBLE_NEGATION", "L_REDUNDANT_IF_BOOL",
    "L_EMPTY_ELSE", "L_IDENTICAL_BRANCHES", "L_SELF_COMPARISON",
    "L_MATCH_IS_PREDICATE", "L_MANUAL_TRY", "L_MANUAL_UNWRAP_OR",
    "L_REDUNDANT_TO_STRING", "L_SB_TO_STRING_LENGTH", "L_SB_WRITE_ALLOC",
    "L_SLICE_EQ_ALLOC", "L_PUSH_LOOP_EXTEND", "L_INDEX_OF_CONTAINS",
    "L_MAP_CONTAINS_THEN_GET", "L_RAW_HEX_PUSH", "L_MAP_GET_IS_SOME",
    "L_TO_BYTES_ALLOC", "L_IF_ELSE_LITERAL_CHAIN", "L_DUP_LITERAL_PREDICATE",
    "L_MANUAL_SEARCH_LOOP",
}
env = os.environ.copy()
env["PION_SRC"] = root
for rel in (
    "examples/cli-guide",
    "examples/relman",
    "examples/relman-min",
    "examples/relman/packages/relcore",
    "benchmarks/cli_rosetta/pion_argp",
    "benchmarks/cli_rosetta/pion_lex",
    "benchmarks/cli_rosetta/pion_small",
    "benchmarks/cli_rosetta/ref/pion_args",
):
    p = subprocess.run([pionc, "lint", "--locked", "--offline", "--json", os.path.join(root, rel)], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env)
    if p.returncode not in (0, 1):
        sys.exit(f"FAIL: pionc lint {rel} exited {p.returncode}: {(p.stdout + p.stderr)[:2000]}")
    d = json.loads(p.stdout)
    diags = d.get("diagnostics")
    if not isinstance(diags, list):
        sys.exit(f"FAIL: pionc lint {rel} missing diagnostics: {p.stdout[:2000]}")
    errs = [x for x in diags if str(x.get("code", "")).startswith("E_")]
    if errs:
        sys.exit(f"FAIL: pionc lint {rel} reported E_*: {errs[:5]}")
    hits = [x for x in diags if x.get("code") in NEW_RULES]
    if hits:
        sys.exit(f"FAIL: {len(hits)} new-rule lint hit(s) in {rel}: {hits[:5]}")
print("[PASS] cli_examples lint: 0 hits across 22 new rules in 8 online targets")
PYEOF
echo "[PASS] cli examples (examples/relman + relcore, examples/cli-guide)"
