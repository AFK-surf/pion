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
      "$pionc" fetch --locked "$root/examples/cli-guide" > /dev/null 2>> "$err_file"; then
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

# The guide's code blocks are copies of the code tested below.
python3 "$root/scripts/guide-snippets.py" --self-test
python3 "$root/scripts/guide-snippets.py" --check
# The five Pion implementations of the benchmark differ only in argument
# parsing and fetch configuration (benchmarks/cli_rosetta/pion_same.py).
python3 "$root/benchmarks/cli_rosetta/pion_same.py" --self-test
python3 "$root/benchmarks/cli_rosetta/pion_same.py"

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
echo "[PASS] cli examples (examples/relman + relcore, examples/cli-guide)"
