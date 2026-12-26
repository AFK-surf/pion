#!/bin/sh
# Size gate on the code + read-only data bytes ("text+rodata") of example
# binaries and of the runtime object (ceilings in benchmarks/example-size.tsv):
# ELF / PE the `size -B` text column, Mach-O the sum of the `__TEXT` sections.
# Linked programs (`hello`, services) are a ratchet whose ceilings follow the
# binary down; `libpionrt` (the whole runtime: pion_rt.o + pion_math.o) is a
# fixed guardrail against runaway runtime growth (48 KiB on Linux / macOS,
# 52 KiB on Windows).
#
#   sh scripts/check-example-size.sh <example> <binary-or-object> [<object>...]
#
# Several files (the members of libpionrt.a) are gated on the sum of their figures.
#   sh scripts/check-example-size.sh --self-test <example> <binary>
#
# Fails when the file is over its ceiling, printing the bytes over, how to find
# what grew, and the C compiler of this host next to the one the ceiling was
# measured with (a compiler update alone moves the size); for a linked program
# (`hello`, services: a ratchet) prints a hint to lower the ceiling when the file
# sits more than 3% under it (Windows `hello`: more than 8% under, and only while
# this sample + 5% stays under the ceiling), never for `libpionrt` (a fixed
# guardrail on the whole runtime object, see benchmarks/example-size.tsv). Targets without a
# row print their measurement and are not gated (exit 0).
# Windows `hello` ceilings are max observed across runner images + 5%, so its
# hint asks to recheck that maximum instead of naming a figure from one sample.
# Over its ceiling, `libpionrt` asks to shrink the runtime, never to raise it.
# --self-test checks the gate itself on a real binary: a ceiling 1 B under the
# measured value must fail, a ceiling equal to it must pass, a ceiling far above
# it hints to lower it for a linked program but not for `libpionrt`, and the
# over / under messages of each kind of row (Windows `hello` included) hold.
# PION_EXAMPLE_SIZE_TSV overrides the table (used by --self-test).
#
# macOS `libpionrt` before CI: the runners have Apple clang 17, a Mac may have a
# newer one, and the two can disagree on what a change saves (931 B with clang 21,
# 619 B on the runner). LLVM 19 agrees with the runners on the difference between
# two trees, not on the total (88 B less), so measure the base commit as well.
# On a Mac, preprocess each tree:
#   for k in CORE IO; do
#     cc -E -std=c11 -Os -mmacosx-version-min=15.0 -DPION_RT_${k}_ONLY -Iruntime runtime/pion_rt.c -o $k.i
#   done
#   cc -E -std=c11 -Os -mmacosx-version-min=15.0 runtime/pion_math.c -o M.i
# Then on any host with LLVM 19 (Debian / Ubuntu: clang-19 and llvm-19):
#   for f in CORE IO M; do
#     clang-19 -target arm64-apple-macosx15.0 -std=c11 -Os -fno-asynchronous-unwind-tables \
#       -ffp-contract=off -fno-jump-tables -g0 -Wno-everything -c $f.i -o $f.o
#   done
#   llvm-size-19 -m CORE.o IO.o M.o | awk '/Section \(__TEXT/ { s += $NF } END { print s }'
# Keep the flags in step with the Darwin ones of scripts/build-runtime.sh. The
# figure that counts is still the runner's.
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

# text+rodata of a native binary (or total wire bytes of a `*.wasm` module,
# gated under target `wasm32`); exits 2 with a clear message when it cannot be read.
wasm_bytes() {
  if [ ! -f "$1" ]; then
    echo "ERROR: example-size: binary not found: $1" >&2
    exit 2
  fi
  _magic="$(od -An -tx1 -N4 "$1" 2>/dev/null | tr -d ' \t\r\n')"
  if [ "$_magic" != "0061736d" ]; then
    echo "ERROR: example-size: not a Wasm module (bad magic '${_magic}'): $1" >&2
    exit 2
  fi
  wc -c < "$1" | tr -d ' '
}

text_rodata() {
  case "$1" in
    *.wasm) wasm_bytes "$1"; return ;;
  esac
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

# Over the ceiling (stderr): <example> <target> <got> <limit> <cc here> <cc of the row> [binary].
report_over() {
  if [ "$2" = wasm32 ]; then
    echo "FAIL: example-size: $1 ($2) wire bytes $3 B > ceiling $4 B (+$(($3 - $4)) B over)" >&2
    echo "  Find what grew against a build of the base commit:" >&2
    echo "    pionc diag wasm-size <new.wasm> --diff <base.wasm> --json" >&2
    echo "  Shrink it, or raise the ceiling in benchmarks/example-size.tsv with a per-item byte account in the pull request description." >&2
    echo "  Toolchain here: $5" >&2
    echo "  Ceiling measured with: ${6:-(not recorded)}" >&2
    return
  fi
  echo "FAIL: example-size: $1 ($2) text+rodata $3 B > ceiling $4 B (+$(($3 - $4)) B over)" >&2
  echo "  Find what grew against a build of the base commit:" >&2
  echo "    pionc diag native-size <new-binary> --diff <base-binary> [--top 40]" >&2
  if [ "$1" = libpionrt ]; then
    echo "  libpionrt is a fixed guardrail against runaway runtime growth (48 KiB on Linux / macOS, 52 KiB on Windows; see benchmarks/example-size.tsv), not a ratchet that follows measurements: shrink the runtime (cold paths under PION_MINSIZE, compiler-only helpers in runtime/pion_cli.c)." >&2
  else
    echo "  Shrink it, or raise the ceiling in benchmarks/example-size.tsv with a per-item byte account in the pull request description." >&2
  fi
  echo "  C compiler here: $5" >&2
  echo "  Ceiling measured with: ${6:-(not recorded)}" >&2
  if [ -n "$6" ] && [ "$6" != "$5" ]; then
    echo "  The compilers differ: if this change does not touch what is built, the runner's compiler moved the size." >&2
    if [ "$1" != libpionrt ]; then
      echo "  Then set the new ceilings in a pull request of their own that changes only benchmarks/example-size.tsv, with the old and new compiler versions and sizes in its description." >&2
    fi
  fi
  _bin="${7:-}"
  if [ "$1" != libpionrt ] && [ "$2" = linux-arm64 ] && [ -n "$_bin" ] && [ -f "$_bin" ] && command -v readelf >/dev/null 2>&1; then
    _comment="$(readelf -p .comment "$_bin" 2>/dev/null || true)"
    case "$_comment" in
      ''|*LLD*|*mold*) ;;
      *)
        echo "  Hint: this binary appears linked with GNU ld (.comment lacks LLD/mold); on Linux ARM64, GNU ld's default --fix-cortex-a53-843419 can insert 4,096 B page-offset-preserving holes in .text. Install lld (pionc auto-selects ld.lld) to avoid 4 KB layout jitter." >&2
        ;;
    esac
  fi
}

# Hint to lower a ratchet ceiling the binary sits well under:
# <example> <target> <got> <limit>. Silent for the libpionrt guardrail.
note_under() {
  [ "$1" != libpionrt ] || return 0
  _under=$(($4 - $3))
  case "$1:$2" in
    hello:windows-*)
      # Ceiling = max observed across runner images + 5%: one sample cannot set
      # it. Hint only when even this sample + 5% leaves more than 3% to spare.
      _new5=$(( ($3 * 105 + 99) / 100 ))
      if [ "$_new5" -lt "$4" ] && [ $((_under * 100)) -gt $(($4 * 8)) ]; then
        echo "[SUMMARY] NOTE: example-size: $1 ($2) is more than 8% under its ceiling; if this is a CI runner, check the max observed across Windows runner images and lower it in benchmarks/example-size.tsv to that max + 5% (this sample + 5%: ${_new5})."
      fi
      ;;
    *)
      if [ $((_under * 100)) -gt $(($4 * 3)) ]; then
        echo "[SUMMARY] NOTE: example-size: $1 ($2) is more than 3% under its ceiling; if this is a CI runner, lower it in benchmarks/example-size.tsv to $(( ($3 * 101 + 99) / 100 )) (measured + 1%)."
      fi
      ;;
  esac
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
  # Far under the ceiling: a ratchet row (hello, a service) hints to lower it,
  # the libpionrt guardrail does not (both pass).
  _ratchet="$ex"
  [ "$_ratchet" != libpionrt ] || _ratchet=hello
  for _ex in libpionrt "$_ratchet"; do
    printf '%s\t%s\t%s\n' "$_ex" "$tgt" "$((got * 2 + 100))" > "$tmp/far.tsv"
    if ! PION_EXAMPLE_SIZE_TSV="$tmp/far.tsv" sh "$0" "$_ex" "$bin" > "$tmp/far.out" 2>&1; then
      cat "$tmp/far.out"
      echo "FAIL: check-example-size self-test: ${_ex} far under its ceiling failed" >&2
      exit 1
    fi
    _hint=no
    grep -q "lower it in benchmarks/example-size.tsv" "$tmp/far.out" && _hint=yes
    _want=yes
    [ "$_ex" != libpionrt ] || _want=no
    if [ "$_hint" != "$_want" ]; then
      cat "$tmp/far.out"
      echo "FAIL: check-example-size self-test: ${_ex} far under its ceiling: hint to lower it printed=${_hint}, want ${_want}" >&2
      exit 1
    fi
  done
  # Over the ceiling, libpionrt asks to shrink the runtime, never to raise the
  # guardrail (also when the compilers differ); a ratchet row may be raised.
  for _ex in libpionrt "$_ratchet"; do
    report_over "$_ex" "$tgt" 101 100 "cc 2" "cc 1" 2> "$tmp/over.out"
    _raise=no
    grep -q "raise the ceiling\|set the new ceilings" "$tmp/over.out" && _raise=yes
    _want=yes
    [ "$_ex" != libpionrt ] || _want=no
    if ! grep -q "(+1 B over)" "$tmp/over.out" || ! grep -q "pionc diag native-size" "$tmp/over.out" || ! grep -q "Ceiling measured with: cc 1" "$tmp/over.out" || [ "$_raise" != "$_want" ]; then
      cat "$tmp/over.out"
      echo "FAIL: check-example-size self-test: ${_ex} over its ceiling: advice to raise it printed=${_raise}, want ${_want} (with bytes over, diag command and both compilers)" >&2
      exit 1
    fi
  done
  # Linux ARM64 GNU ld Erratum 843419 diagnostic: fires only for linked
  # programs on linux-arm64 whose .comment lacks LLD/mold.
  if command -v readelf >/dev/null 2>&1; then
    _c="$(readelf -p .comment "$bin" 2>/dev/null || true)"
    if [ -n "$_c" ]; then
      report_over libpionrt linux-arm64 101 100 "cc 2" "cc 1" "$bin" 2> "$tmp/ld-rt.out"
      if grep -q "843419" "$tmp/ld-rt.out"; then
        cat "$tmp/ld-rt.out"
        echo "FAIL: check-example-size self-test: libpionrt must not print the GNU ld 843419 hint" >&2
        exit 1
      fi
      report_over "$_ratchet" linux-x86_64 101 100 "cc 2" "cc 1" "$bin" 2> "$tmp/ld-x64.out"
      if grep -q "843419" "$tmp/ld-x64.out"; then
        cat "$tmp/ld-x64.out"
        echo "FAIL: check-example-size self-test: linux-x86_64 must not print the GNU ld 843419 hint" >&2
        exit 1
      fi
      report_over "$_ratchet" linux-arm64 101 100 "cc 2" "cc 1" "$bin" 2> "$tmp/ld-arm64.out"
      case "$_c" in
        *LLD*|*mold*)
          if grep -q "843419" "$tmp/ld-arm64.out"; then
            cat "$tmp/ld-arm64.out"
            echo "FAIL: check-example-size self-test: linux-arm64 LLD/mold binary must not print the GNU ld 843419 hint" >&2
            exit 1
          fi
          ;;
        *)
          if ! grep -q "843419" "$tmp/ld-arm64.out" || ! grep -q "ld\.lld" "$tmp/ld-arm64.out"; then
            cat "$tmp/ld-arm64.out"
            echo "FAIL: check-example-size self-test: linux-arm64 non-LLD/mold binary must print the GNU ld 843419 + ld.lld hint" >&2
            exit 1
          fi
          ;;
      esac
    fi
  fi
  # The under-ceiling hint of every kind of row, Windows hello included:
  # <example> <target> <got> <limit> <want: none, +1% figure, or max-observed>.
  while read -r _ex _t _got _lim _want; do
    note_under "$_ex" "$_t" "$_got" "$_lim" > "$tmp/note.out"
    case "$_want" in
      none) ! grep -q . "$tmp/note.out" ;;
      max) grep -q "max observed across Windows runner images" "$tmp/note.out" && ! grep -q "measured + 1%" "$tmp/note.out" ;;
      *) grep -q "lower it in benchmarks/example-size.tsv to ${_want} (measured + 1%)" "$tmp/note.out" ;;
    esac || {
      cat "$tmp/note.out"
      echo "FAIL: check-example-size self-test: hint for ${_ex} (${_t}) at ${_got} B under ${_lim} B: want ${_want}" >&2
      exit 1
    }
  done <<EOF_NOTES
libpionrt linux-x86_64 30000 49152 none
libpionrt windows-x86_64 30000 53248 none
hello linux-x86_64 9000 9400 9090
hello linux-x86_64 9000 9200 none
pion_station windows-x86_64 9000 9400 9090
hello windows-x86_64 19000 20442 none
hello windows-x86_64 18000 20442 max
hello windows-arm64 9684 10597 max
hello windows-arm64 10092 10597 none
EOF_NOTES
  if grep -q "Illegal number\|integer expression" "$tmp/missing.out" "$tmp/dup.out"; then
    echo "FAIL: check-example-size self-test: failed on a shell arithmetic error" >&2
    exit 1
  fi
  # Wasm32 raw wire-byte gating: magic check, ceiling - 1 fails with diag wasm-size, equal passes, far under hints.
  printf '\000asm\001\000\000\000' > "$tmp/tiny.wasm"
  printf 'json_query\twasm32\t7\n' > "$tmp/w_under.tsv"
  if PION_EXAMPLE_SIZE_TSV="$tmp/w_under.tsv" sh "$0" json_query "$tmp/tiny.wasm" > "$tmp/w_under.out" 2>&1; then
    cat "$tmp/w_under.out"
    echo "FAIL: check-example-size self-test: wasm32 ceiling 7 B did not fail for 8 B module" >&2
    exit 1
  fi
  grep -q "(+1 B over)" "$tmp/w_under.out" && grep -q "pionc diag wasm-size" "$tmp/w_under.out" || {
    cat "$tmp/w_under.out"
    echo "FAIL: check-example-size self-test: wasm32 over-ceiling report missing delta or diag hint" >&2
    exit 1
  }
  printf 'json_query\twasm32\t8\n' > "$tmp/w_eq.tsv"
  if ! PION_EXAMPLE_SIZE_TSV="$tmp/w_eq.tsv" sh "$0" json_query "$tmp/tiny.wasm" > "$tmp/w_eq.out" 2>&1; then
    cat "$tmp/w_eq.out"
    echo "FAIL: check-example-size self-test: wasm32 ceiling 8 B failed for 8 B module" >&2
    exit 1
  fi
  printf 'json_query\twasm32\t100\n' > "$tmp/w_far.tsv"
  if ! PION_EXAMPLE_SIZE_TSV="$tmp/w_far.tsv" sh "$0" json_query "$tmp/tiny.wasm" > "$tmp/w_far.out" 2>&1 || ! grep -q "lower it in benchmarks/example-size.tsv" "$tmp/w_far.out"; then
    cat "$tmp/w_far.out"
    echo "FAIL: check-example-size self-test: wasm32 far-under did not pass with lower hint" >&2
    exit 1
  fi
  echo 'not-wasm' > "$tmp/bad.wasm"
  if PION_EXAMPLE_SIZE_TSV="$tmp/w_eq.tsv" sh "$0" json_query "$tmp/bad.wasm" > "$tmp/w_bad.out" 2>&1 || ! grep -q "not a Wasm module" "$tmp/w_bad.out"; then
    cat "$tmp/w_bad.out"
    echo "FAIL: check-example-size self-test: bad wasm magic did not fail clearly" >&2
    exit 1
  fi
  echo "[PASS] check-example-size self-test (${ex}: ceiling ${got} - 1 B fails, ${got} B passes; missing binary and duplicated row fail clearly; far under: ${_ratchet} hints to lower, libpionrt does not; over: libpionrt never asks to raise; Windows hello hints from max observed + 5%; wasm32 wire-byte gate ok)"
  exit 0
fi

[ "$#" -ge 2 ] || { echo "usage: $0 [--self-test] <example> <binary-or-object> [<object>...]" >&2; exit 2; }
ex="$1"
bin="$2"
shift 2
# text+rodata of $bin plus that of each further object ("$@": the other
# members of libpionrt.a).
text_rodata_all() {
  _sum="$(text_rodata "$bin")" || exit 2
  for _o in "$@"; do
    _v="$(text_rodata "$_o")" || exit 2
    _sum=$((_sum + _v))
  done
  printf '%s\n' "$_sum"
}
tsv="${PION_EXAMPLE_SIZE_TSV:-$ROOT_DIR/benchmarks/example-size.tsv}"
case "$bin" in
  *.wasm)
    tgt=wasm32
    metric="wire bytes"
    cc_now="pionc --target wasm32 --no-wasm-opt --no-provenance"
    ;;
  *)
    tgt="$(host_target)"
    metric="text+rodata"
    cc_now="$(host_cc_version)"
    ;;
esac
if [ ! -f "$tsv" ]; then
  echo "ERROR: example-size: ceiling table not found: $tsv" >&2
  exit 2
fi
rows="$(awk -F '\t' -v e="$ex" -v t="$tgt" '$1 == e && $2 == t' "$tsv" | wc -l | tr -d ' ')"
if [ "$rows" -eq 0 ]; then
  got="$(text_rodata_all "$@")" || exit 2
  echo "[SUMMARY] example-size: ${ex} (${tgt}) ${metric} ${got} B, no ceiling for this target in $(basename "$tsv"): not gated (cc: ${cc_now})"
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
got="$(text_rodata_all "$@")" || exit 2
if [ "$got" -gt "$limit" ]; then
  report_over "$ex" "$tgt" "$got" "$limit" "$cc_now" "$cc_row" "$bin"
  exit 1
fi
under=$((limit - got))
# `[SUMMARY] ` lines also surface from the parallel E2E pool (run-e2e-parallel.sh).
echo "[SUMMARY] example-size: ${ex} (${tgt}) ${metric} ${got} B <= ceiling ${limit} B (${under} B under; cc: ${cc_now})"
note_under "$ex" "$tgt" "$got" "$limit"
