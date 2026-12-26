#!/bin/sh
# `#derive(Json)` encode / decode against Rust serde_json and Go encoding/json
# (benchmarks/derive_json/{pion,rust,go}, same data, identical stdout checksum
# required). Usage: sh scripts/bench-derive-json.sh [--quick]
set -eu

export PATH="$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/go/bin:/usr/bin:/bin:$PATH"
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
B="$ROOT_DIR/benchmarks/derive_json"
PIONC="${PIONC:-$ROOT_DIR/out/pionc2}"
WARMUP=1
RUNS=5
[ "${1:-}" = "--quick" ] && RUNS=1

W=$(mktemp -d "${TMPDIR:-/tmp}/pion-bench-derive.XXXXXX")
trap 'rm -rf "$W"' EXIT
clang -O2 -o "$W/bench_measure" "$ROOT_DIR/benchmarks/tools/bench_measure.c"

(cd "$B/pion" && PION_CACHE_DIR="$W/cas" "$PIONC" build --release -o "$W/pion" .)
(cd "$B/rust" && CARGO_TARGET_DIR="$W/target" cargo build --release -q && cp "$W/target/release/bench-derive-json" "$W/rust")
(cd "$B/go" && go build -o "$W/go" .)

for mode in encode decode numbers; do
  expected=""
  echo ">>> $mode ($WARMUP warmup + $RUNS runs)"
  for lang in pion rust go; do
    line=$("$W/bench_measure" exec "$WARMUP" "$RUNS" -- "$W/$lang" "$mode")
    med=$(printf '%s' "$line" | cut -f1)
    rss=$(printf '%s' "$line" | cut -f4)
    ck=$(printf '%s' "$line" | cut -f6)
    if [ -z "$expected" ]; then
      expected="$ck"
    elif [ "$ck" != "$expected" ]; then
      echo "FATAL: checksum mismatch in $mode: $lang printed '$ck', expected '$expected'" >&2
      exit 1
    fi
    printf '  %-5s %9s ms  RSS %6s MB  %s\n' "$lang" "$med" "$rss" "$ck"
  done
done
