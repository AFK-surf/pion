#!/bin/sh
# Ratchet gate on the text+rodata bytes of example binaries
# (ceilings in benchmarks/example-size.tsv; text+rodata = `size -B` text column).
#
#   sh scripts/check-example-size.sh <example> <binary>
#   sh scripts/check-example-size.sh --self-test <example> <binary>
#
# Fails when the binary is over its ceiling, printing the bytes over and how to
# find what grew; prints a hint to lower the ceiling when the binary sits more
# than 3% under it. Hosts or examples without a row are skipped (exit 0).
# --self-test checks the gate itself on a real binary: a ceiling 1 B under the
# measured value must fail, a ceiling equal to it must pass.
# PION_EXAMPLE_SIZE_TSV overrides the table (used by --self-test).
set -eu

ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"

host_target() {
  os="$(uname -s | tr 'A-Z' 'a-z')"
  arch="$(uname -m)"
  case "$arch" in
    amd64) arch=x86_64 ;;
    aarch64) arch=arm64 ;;
  esac
  printf '%s-%s\n' "$os" "$arch"
}

# text+rodata of a binary; exits 2 with a clear message when it cannot be read.
text_rodata() {
  if [ ! -f "$1" ]; then
    echo "ERROR: example-size: binary not found: $1" >&2
    exit 2
  fi
  if ! command -v size >/dev/null 2>&1; then
    echo "ERROR: example-size: \`size\` (binutils) is not on PATH; cannot measure $1" >&2
    exit 2
  fi
  v="$(size -B "$1" 2>/dev/null | awk 'NR == 2 { print $1 }')"
  case "$v" in
    ''|*[!0-9]*)
      echo "ERROR: example-size: \`size -B $1\` gave no text column (got '${v}')" >&2
      exit 2
      ;;
  esac
  printf '%s\n' "$v"
}

if [ "${1:-}" = "--self-test" ]; then
  [ "$#" -eq 3 ] || { echo "usage: $0 --self-test <example> <binary>" >&2; exit 2; }
  ex="$2"
  bin="$3"
  tgt="$(host_target)"
  got="$(text_rodata "$bin")" || exit 2
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' EXIT
  printf '%s\t%s\t%s\n' "$ex" "$tgt" "$((got - 1))" > "$tmp/under.tsv"
  if PION_EXAMPLE_SIZE_TSV="$tmp/under.tsv" sh "$0" "$ex" "$bin" > "$tmp/under.out" 2>&1; then
    cat "$tmp/under.out"
    echo "FAIL: check-example-size self-test: a ceiling 1 B under ${got} B did not fail" >&2
    exit 1
  fi
  grep -q "(+1 B over)" "$tmp/under.out" || {
    cat "$tmp/under.out"
    echo "FAIL: check-example-size self-test: over-ceiling report lacks the bytes over" >&2
    exit 1
  }
  printf '%s\t%s\t%s\n' "$ex" "$tgt" "$got" > "$tmp/equal.tsv"
  if ! PION_EXAMPLE_SIZE_TSV="$tmp/equal.tsv" sh "$0" "$ex" "$bin" > "$tmp/equal.out" 2>&1; then
    cat "$tmp/equal.out"
    echo "FAIL: check-example-size self-test: a ceiling equal to ${got} B failed" >&2
    exit 1
  fi
  # The gate must fail clearly, never on a shell arithmetic error:
  # a binary it cannot measure, and an example listed twice.
  if PION_EXAMPLE_SIZE_TSV="$tmp/equal.tsv" sh "$0" "$ex" "$tmp/missing-binary" > "$tmp/missing.out" 2>&1 || ! grep -q "binary not found" "$tmp/missing.out"; then
    cat "$tmp/missing.out"
    echo "FAIL: check-example-size self-test: a missing binary did not fail with a clear message" >&2
    exit 1
  fi
  printf '%s\t%s\t%s\n' "$ex" "$tgt" "$got" "$ex" "$tgt" "$got" > "$tmp/dup.tsv"
  if PION_EXAMPLE_SIZE_TSV="$tmp/dup.tsv" sh "$0" "$ex" "$bin" > "$tmp/dup.out" 2>&1 || ! grep -q "has 2 rows" "$tmp/dup.out"; then
    cat "$tmp/dup.out"
    echo "FAIL: check-example-size self-test: a duplicated row did not fail with a clear message" >&2
    exit 1
  fi
  if grep -q "Illegal number\|integer expression" "$tmp/missing.out" "$tmp/dup.out"; then
    echo "FAIL: check-example-size self-test: failed on a shell arithmetic error" >&2
    exit 1
  fi
  echo "[PASS] check-example-size self-test (${ex}: ceiling ${got} - 1 B fails, ${got} B passes; missing binary and duplicated row fail clearly)"
  exit 0
fi

[ "$#" -eq 2 ] || { echo "usage: $0 [--self-test] <example> <binary>" >&2; exit 2; }
ex="$1"
bin="$2"
tsv="${PION_EXAMPLE_SIZE_TSV:-$ROOT_DIR/benchmarks/example-size.tsv}"
tgt="$(host_target)"
if [ ! -f "$tsv" ]; then
  echo "ERROR: example-size: ceiling table not found: $tsv" >&2
  exit 2
fi
rows="$(awk -F '\t' -v e="$ex" -v t="$tgt" '$1 == e && $2 == t' "$tsv" | wc -l | tr -d ' ')"
if [ "$rows" -eq 0 ]; then
  echo "example-size: ${ex} (${tgt}): no ceiling in $(basename "$tsv"), skipped"
  exit 0
fi
if [ "$rows" -gt 1 ]; then
  echo "ERROR: example-size: ${ex} (${tgt}) has ${rows} rows in $(basename "$tsv"); keep exactly one" >&2
  exit 2
fi
limit="$(awk -F '\t' -v e="$ex" -v t="$tgt" '$1 == e && $2 == t { print $3 }' "$tsv")"
case "$limit" in
  ''|*[!0-9]*)
    echo "ERROR: example-size: ${ex} (${tgt}) ceiling '${limit}' in $(basename "$tsv") is not a byte count" >&2
    exit 2
    ;;
esac
got="$(text_rodata "$bin")" || exit 2
if [ "$got" -gt "$limit" ]; then
  echo "FAIL: example-size: ${ex} (${tgt}) text+rodata ${got} B > ceiling ${limit} B (+$((got - limit)) B over)" >&2
  echo "  Find what grew against a build of the base commit:" >&2
  echo "    pionc diag native-size <new-binary> --diff <base-binary> [--top 40]" >&2
  echo "  Shrink it, or raise the ceiling in benchmarks/example-size.tsv with a per-item byte account in the pull request description." >&2
  exit 1
fi
under=$((limit - got))
# `[SUMMARY] ` lines also surface from the parallel E2E pool (run-e2e-parallel.sh).
echo "[SUMMARY] example-size: ${ex} (${tgt}) text+rodata ${got} B <= ceiling ${limit} B (${under} B under)"
# More than 3% under: the ceiling should follow the binary down.
if [ $((under * 100)) -gt $((limit * 3)) ]; then
  new=$(( (got * 101 + 99) / 100 ))
  echo "[SUMMARY] NOTE: example-size: ${ex} (${tgt}) is more than 3% under its ceiling; if this is CI's Linux x86_64 job, lower it in benchmarks/example-size.tsv to ${new} (measured + 1%)."
fi
