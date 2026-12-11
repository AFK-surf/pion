#!/bin/sh
# Ratchet gate on the code + read-only data bytes ("text+rodata") of example
# binaries and of the runtime object (ceilings in benchmarks/example-size.tsv):
# ELF / PE the `size -B` text column, Mach-O the sum of the `__TEXT` sections.
#
#   sh scripts/check-example-size.sh <example> <binary-or-object>
#   sh scripts/check-example-size.sh --self-test <example> <binary>
#
# Fails when the file is over its ceiling, printing the bytes over, how to find
# what grew, and the C compiler of this host next to the one the ceiling was
# measured with (a compiler update alone moves the size); prints a hint to
# lower the ceiling when the file sits more than 3% under it. Targets without a
# row print their measurement and are not gated (exit 0).
# --self-test checks the gate itself on a real binary: a ceiling 1 B under the
# measured value must fail, a ceiling equal to it must pass.
# PION_EXAMPLE_SIZE_TSV overrides the table (used by --self-test).
set -eu

ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"

host_target() {
  case "$(uname -s)" in
    Darwin) os=darwin ;;
    Linux) os=linux ;;
    MINGW*|MSYS*|CYGWIN*|*_NT-*) os=windows ;;
    *) os="$(uname -s | tr 'A-Z' 'a-z')" ;;
  esac
  arch="$(uname -m)"
  if [ "$os" = windows ]; then
    # MSYS2's own runtime is x86_64 on ARM64 hosts: the toolchain decides.
    . "$ROOT_DIR/scripts/win-arch.sh"
    arch="$(pion_win_arch "${CC:-}")"
  fi
  case "$arch" in
    amd64) arch=x86_64 ;;
    aarch64) arch=arm64 ;;
  esac
  printf '%s-%s\n' "$os" "$arch"
}

# First line of the host C compiler's --version (the one build-runtime.sh uses).
host_cc_version() {
  _cc="${CC:-}"
  if [ -z "$_cc" ]; then
    case "$(uname -s)" in
      Darwin) _cc=clang ;;
      MINGW*|MSYS*|CYGWIN*|*_NT-*) if command -v gcc >/dev/null 2>&1; then _cc=gcc; else _cc=clang; fi ;;
      *) _cc=cc ;;
    esac
  fi
  _v="$("$_cc" --version 2>/dev/null | head -n 1 | tr -d '\r' | tr '\t' ' ')"
  printf '%s\n' "${_v:-unknown}"
}

# text+rodata of a binary; exits 2 with a clear message when it cannot be read.
text_rodata() {
  if [ ! -f "$1" ]; then
    echo "ERROR: example-size: binary not found: $1" >&2
    exit 2
  fi
  _size=size
  command -v size >/dev/null 2>&1 || _size=llvm-size
  if ! command -v "$_size" >/dev/null 2>&1; then
    echo "ERROR: example-size: \`size\` (binutils or LLVM) is not on PATH; cannot measure $1" >&2
    exit 2
  fi
  if [ "$(uname -s)" = Darwin ]; then
    # Mach-O: every section of the __TEXT segment (code, stubs, C strings,
    # constants, unwind info), without the segment's page padding.
    # Executables list sections under their `Segment __TEXT` line,
    # objects (one unnamed segment) as `Section (__TEXT, <name>)`.
    v="$("$_size" -m "$1" 2>/dev/null | awk '
      /^Segment __TEXT/ { f = 1; next }
      /^Segment / { f = 0; next }
      /Section \(__TEXT, / || (f && /Section /) { gsub(/[():]/, ""); s += $NF; n++ }
      END { if (n) print s }')"
  else
    v="$("$_size" -B "$1" 2>/dev/null | awk 'NR == 2 { print $1 }')"
  fi
  case "$v" in
    ''|*[!0-9]*)
      echo "ERROR: example-size: \`$_size\` on $1 gave no text+rodata figure (got '${v}')" >&2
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
cc_now="$(host_cc_version)"
rows="$(awk -F '\t' -v e="$ex" -v t="$tgt" '$1 == e && $2 == t' "$tsv" | wc -l | tr -d ' ')"
if [ "$rows" -eq 0 ]; then
  got="$(text_rodata "$bin")" || exit 2
  echo "[SUMMARY] example-size: ${ex} (${tgt}) text+rodata ${got} B, no ceiling for this target in $(basename "$tsv"): not gated (cc: ${cc_now})"
  exit 0
fi
if [ "$rows" -gt 1 ]; then
  echo "ERROR: example-size: ${ex} (${tgt}) has ${rows} rows in $(basename "$tsv"); keep exactly one" >&2
  exit 2
fi
limit="$(awk -F '\t' -v e="$ex" -v t="$tgt" '$1 == e && $2 == t { print $3 }' "$tsv")"
cc_row="$(awk -F '\t' -v e="$ex" -v t="$tgt" '$1 == e && $2 == t { print $4 }' "$tsv")"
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
  echo "  C compiler here: ${cc_now}" >&2
  echo "  Ceiling measured with: ${cc_row:-(not recorded)}" >&2
  if [ -n "$cc_row" ] && [ "$cc_row" != "$cc_now" ]; then
    echo "  The compilers differ: if this change does not touch what is built, the runner's compiler moved the size." >&2
    echo "  Then set the new ceilings in a pull request of their own that changes only benchmarks/example-size.tsv, with the old and new compiler versions and sizes in its description." >&2
  fi
  exit 1
fi
under=$((limit - got))
# `[SUMMARY] ` lines also surface from the parallel E2E pool (run-e2e-parallel.sh).
echo "[SUMMARY] example-size: ${ex} (${tgt}) text+rodata ${got} B <= ceiling ${limit} B (${under} B under; cc: ${cc_now})"
# More than 3% under: the ceiling should follow the binary down.
if [ $((under * 100)) -gt $((limit * 3)) ]; then
  new=$(( (got * 101 + 99) / 100 ))
  echo "[SUMMARY] NOTE: example-size: ${ex} (${tgt}) is more than 3% under its ceiling; if this is a CI runner, lower it in benchmarks/example-size.tsv to ${new} (measured + 1%)."
fi
