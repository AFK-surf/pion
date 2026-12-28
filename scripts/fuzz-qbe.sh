#!/usr/bin/env bash
# Randomized differential fuzzer for QBE backends and direct object encoders.
#
# Modes:
#   Differential mode:
#     scripts/fuzz-qbe.sh --ref <target,arch,qbe> --new <target,arch,qbe> \
#       [--seeds 1..24 | --seed S] [--count 300] [--jobs N] [--out DIR]
#
#   Single-binary asm-vs-obj mode:
#     scripts/fuzz-qbe.sh --asm-vs-obj <qbe> [--target <t>] [--arch <a>] \
#       [--seeds 1..2 | --seed S] [--count 300] [--jobs N] [--out DIR]
#
# Exit codes:
#   0  all functions match (0 differences)
#   1  at least one difference found (prints first differing function f<k>)
#   2  invalid arguments or compile/link/run error
#
# Compatible with macOS bash 3.2 and Linux bash (no GNU-only flags).
set -euo pipefail

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
GEN="$SCRIPT_DIR/fuzz-qbe-gen.py"
DRV="$SCRIPT_DIR/fuzz-qbe-drv.c"

usage() {
  cat <<'EOF'
Usage:
  scripts/fuzz-qbe.sh --ref <target,arch,qbe> --new <target,arch,qbe> \
    [--seeds A..B | --seed S] [--count N] [--jobs N] [--out DIR]

  scripts/fuzz-qbe.sh --asm-vs-obj <qbe> [--target <t>] [--arch <a>] \
    [--seeds A..B | --seed S] [--count N] [--jobs N] [--out DIR]

Defaults:
  --seeds  1..24 (differential) or 1..2 (--asm-vs-obj)
  --count  300
  --jobs   min(nproc, 8)
  --out    temporary directory created with mktemp -d (removed on exit)

Exit codes:
  0  0 differences
  1  difference detected (reports first differing function f<k>)
  2  invalid arguments or compile/link/run error
EOF
}

die2() {
  echo "fuzz-qbe: ERROR: $*" >&2
  exit 2
}

detect_jobs() {
  local n=""
  if command -v nproc >/dev/null 2>&1; then
    n=$(nproc 2>/dev/null || true)
  elif command -v getconf >/dev/null 2>&1; then
    n=$(getconf _NPROCESSORS_ONLN 2>/dev/null || true)
  elif command -v sysctl >/dev/null 2>&1; then
    n=$(sysctl -n hw.logicalcpu 2>/dev/null || true)
  fi
  case "$n" in
    ""|*[!0-9]*|0*) n=4 ;;
  esac
  if [ "$n" -gt 8 ]; then
    n=8
  fi
  if [ "$n" -lt 1 ]; then
    n=1
  fi
  printf '%s\n' "$n"
}

detect_host_target() {
  local os arch
  os=$(uname -s)
  arch=$(uname -m)
  case "$os" in
    Darwin)
      case "$arch" in
        arm64|aarch64) printf '%s\n' "arm64_apple" ;;
        x86_64|amd64)  printf '%s\n' "amd64_apple" ;;
        *) die2 "unsupported Darwin host arch '$arch'; pass --target explicitly" ;;
      esac
      ;;
    Linux)
      case "$arch" in
        x86_64|amd64)  printf '%s\n' "amd64_sysv" ;;
        arm64|aarch64) printf '%s\n' "arm64" ;;
        *) die2 "unsupported Linux host arch '$arch'; pass --target explicitly" ;;
      esac
      ;;
    *)
      die2 "unsupported host OS '$os'; pass --target explicitly"
      ;;
  esac
}

arch_for_target() {
  case "$1" in
    arm64*) printf '%s\n' "arm64" ;;
    amd64*) printf '%s\n' "x86_64" ;;
    rv64*)  printf '%s\n' "riscv64" ;;
    *)
      local m
      m=$(uname -m)
      case "$m" in
        aarch64) printf '%s\n' "arm64" ;;
        amd64)   printf '%s\n' "x86_64" ;;
        *)       printf '%s\n' "$m" ;;
      esac
      ;;
  esac
}

validate_arch() {
  local t="$1"
  local a="$2"
  local label="$3"
  case "$a" in
    arm64|x86_64|riscv64) ;;
    *) die2 "$label: invalid arch '$a' (expected arm64, x86_64, or riscv64)" ;;
  esac
  case "$t" in
    arm64*) [ "$a" = "arm64" ] || die2 "$label: arch '$a' does not match target '$t' (expected arm64)" ;;
    amd64*) [ "$a" = "x86_64" ] || die2 "$label: arch '$a' does not match target '$t' (expected x86_64)" ;;
    rv64*)  [ "$a" = "riscv64" ] || die2 "$label: arch '$a' does not match target '$t' (expected riscv64)" ;;
  esac
}

resolve_exe() {
  local raw="$1"
  local label="$2"
  local resolved=""
  [ -n "$raw" ] || die2 "$label: empty executable path"
  case "$raw" in
    /*)
      resolved="$raw"
      ;;
    */*)
      resolved="$PWD/$raw"
      ;;
    *)
      resolved=$(command -v "$raw" 2>/dev/null || true)
      if [ -z "$resolved" ]; then
        die2 "$label: executable not found: $raw"
      fi
      ;;
  esac
  if [ ! -f "$resolved" ] || [ ! -x "$resolved" ]; then
    die2 "$label: not an executable file: $raw"
  fi
  printf '%s\n' "$resolved"
}

parse_spec() {
  local spec="$1"
  local label="$2"
  case "$spec" in
    *,*,*,*) die2 "$label: expected target,arch,qbe (got '$spec')" ;;
    *,*,*)   ;;
    *)       die2 "$label: expected target,arch,qbe (got '$spec')" ;;
  esac
  local rest t a q
  t="${spec%%,*}"
  rest="${spec#*,}"
  a="${rest%%,*}"
  q="${rest#*,}"
  [ -n "$t" ] || die2 "$label: empty target in '$spec'"
  [ -n "$a" ] || die2 "$label: empty arch in '$spec'"
  [ -n "$q" ] || die2 "$label: empty qbe path in '$spec'"
  validate_arch "$t" "$a" "$label"
  q=$(resolve_exe "$q" "$label")
  SPEC_T="$t"
  SPEC_A="$a"
  SPEC_Q="$q"
}

is_pos_int() {
  case "$1" in
    [1-9]|[1-9][0-9]|[1-9][0-9][0-9]|[1-9][0-9][0-9][0-9]|[1-9][0-9][0-9][0-9][0-9]|[1-9][0-9][0-9][0-9][0-9][0-9]|[1-9][0-9][0-9][0-9][0-9][0-9][0-9])
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

is_uint() {
  case "$1" in
    ""|*[!0-9]*) return 1 ;;
    *)
      if [ "${#1}" -gt 9 ]; then
        return 1
      fi
      return 0
      ;;
  esac
}

parse_single_seed() {
  local raw="$1"
  is_uint "$raw" || die2 "invalid --seed value '$raw' (expected a single non-negative integer)"
  SEED_LO=$((10#$raw))
  SEED_HI=$SEED_LO
}

parse_seeds() {
  local raw="$1"
  case "$raw" in
    *..*..*)
      die2 "invalid --seeds value '$raw' (expected A..B or S)"
      ;;
    *..*)
      local lo="${raw%%..*}"
      local hi="${raw#*..}"
      is_uint "$lo" || die2 "invalid --seeds start '$lo'"
      is_uint "$hi" || die2 "invalid --seeds end '$hi'"
      SEED_LO=$((10#$lo))
      SEED_HI=$((10#$hi))
      if [ "$SEED_LO" -gt "$SEED_HI" ]; then
        die2 "invalid --seeds range '$raw' (start > end)"
      fi
      ;;
    *)
      is_uint "$raw" || die2 "invalid --seeds value '$raw' (expected A..B or S)"
      SEED_LO=$((10#$raw))
      SEED_HI=$SEED_LO
      ;;
  esac
}

HAS_REF=0
HAS_NEW=0
HAS_ASM_OBJ=0
HAS_TARGET=0
HAS_ARCH=0
HAS_SEEDS=0
HAS_SEED=0
HAS_JOBS=0
HAS_OUT=0
REF_SPEC=""
NEW_SPEC=""
ASM_OBJ_QBE=""
TARGET_OPT=""
ARCH_OPT=""
SEEDS_OPT=""
SEED_OPT=""
COUNT=300
JOBS=""
OUT_OPT=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    --ref)
      [ "$#" -ge 2 ] || die2 "missing value for --ref"
      HAS_REF=1
      REF_SPEC="$2"
      shift 2
      ;;
    --new)
      [ "$#" -ge 2 ] || die2 "missing value for --new"
      HAS_NEW=1
      NEW_SPEC="$2"
      shift 2
      ;;
    --asm-vs-obj)
      [ "$#" -ge 2 ] || die2 "missing value for --asm-vs-obj"
      HAS_ASM_OBJ=1
      ASM_OBJ_QBE="$2"
      shift 2
      ;;
    --target)
      [ "$#" -ge 2 ] || die2 "missing value for --target"
      HAS_TARGET=1
      TARGET_OPT="$2"
      shift 2
      ;;
    --arch)
      [ "$#" -ge 2 ] || die2 "missing value for --arch"
      HAS_ARCH=1
      ARCH_OPT="$2"
      shift 2
      ;;
    --seeds)
      [ "$#" -ge 2 ] || die2 "missing value for --seeds"
      HAS_SEEDS=1
      SEEDS_OPT="$2"
      shift 2
      ;;
    --seed)
      [ "$#" -ge 2 ] || die2 "missing value for --seed"
      HAS_SEED=1
      SEED_OPT="$2"
      shift 2
      ;;
    --count)
      [ "$#" -ge 2 ] || die2 "missing value for --count"
      COUNT="$2"
      shift 2
      ;;
    --jobs)
      [ "$#" -ge 2 ] || die2 "missing value for --jobs"
      HAS_JOBS=1
      JOBS="$2"
      shift 2
      ;;
    --out)
      [ "$#" -ge 2 ] || die2 "missing value for --out"
      HAS_OUT=1
      OUT_OPT="$2"
      shift 2
      ;;
    *)
      die2 "unknown argument: $1"
      ;;
  esac
done

[ -f "$GEN" ] || die2 "missing generator: $GEN"
[ -f "$DRV" ] || die2 "missing driver: $DRV"

if [ "$HAS_SEEDS" -eq 1 ] && [ "$HAS_SEED" -eq 1 ]; then
  die2 "cannot combine --seeds and --seed"
fi
if [ "$HAS_SEEDS" -eq 1 ] && [ -z "$SEEDS_OPT" ]; then
  die2 "empty value for --seeds"
fi
if [ "$HAS_SEED" -eq 1 ] && [ -z "$SEED_OPT" ]; then
  die2 "empty value for --seed"
fi
if [ "$HAS_TARGET" -eq 1 ] && [ -z "$TARGET_OPT" ]; then
  die2 "empty value for --target"
fi
if [ "$HAS_ARCH" -eq 1 ] && [ -z "$ARCH_OPT" ]; then
  die2 "empty value for --arch"
fi
if [ "$HAS_OUT" -eq 1 ] && [ -z "$OUT_OPT" ]; then
  die2 "empty value for --out"
fi

is_pos_int "$COUNT" || die2 "invalid --count '$COUNT' (must be a positive integer)"

if [ "$HAS_JOBS" -eq 1 ]; then
  is_pos_int "$JOBS" || die2 "invalid --jobs '$JOBS' (must be a positive integer)"
else
  JOBS=$(detect_jobs)
fi

MODE=""
REF_T=""
REF_A=""
REF_Q=""
REF_KIND="asm"
NEW_T=""
NEW_A=""
NEW_Q=""
NEW_KIND="asm"

if [ "$HAS_ASM_OBJ" -eq 1 ]; then
  if [ "$HAS_REF" -eq 1 ] || [ "$HAS_NEW" -eq 1 ]; then
    die2 "cannot combine --asm-vs-obj with --ref or --new"
  fi
  [ -n "$ASM_OBJ_QBE" ] || die2 "empty value for --asm-vs-obj"
  MODE="asm-vs-obj"
  SINGLE_Q=$(resolve_exe "$ASM_OBJ_QBE" "--asm-vs-obj")
  if [ "$HAS_TARGET" -eq 1 ]; then
    HOST_T="$TARGET_OPT"
  else
    HOST_T=$(detect_host_target)
  fi
  case "$HOST_T" in
    amd64_apple|rv64)
      die2 "--asm-vs-obj is not supported for target '$HOST_T' (QBE --obj supports arm64_apple, arm64_win, arm64, amd64_win, and amd64_sysv)"
      ;;
  esac
  if [ "$HAS_ARCH" -eq 1 ]; then
    HOST_A="$ARCH_OPT"
  else
    HOST_A=$(arch_for_target "$HOST_T")
  fi
  validate_arch "$HOST_T" "$HOST_A" "--arch"
  REF_T="$HOST_T"
  REF_A="$HOST_A"
  REF_Q="$SINGLE_Q"
  REF_KIND="asm"
  NEW_T="$HOST_T"
  NEW_A="$HOST_A"
  NEW_Q="$SINGLE_Q"
  NEW_KIND="obj"
  if [ "$HAS_SEED" -eq 1 ]; then
    parse_single_seed "$SEED_OPT"
  elif [ "$HAS_SEEDS" -eq 1 ]; then
    parse_seeds "$SEEDS_OPT"
  else
    SEED_LO=1
    SEED_HI=2
  fi
else
  if [ "$HAS_REF" -eq 0 ] || [ "$HAS_NEW" -eq 0 ]; then
    die2 "must specify either (--ref <t,a,qbe> --new <t,a,qbe>) or (--asm-vs-obj <qbe>)"
  fi
  if [ "$HAS_TARGET" -eq 1 ] || [ "$HAS_ARCH" -eq 1 ]; then
    die2 "--target and --arch are only valid with --asm-vs-obj"
  fi
  MODE="diff"
  parse_spec "$REF_SPEC" "--ref"
  REF_T="$SPEC_T"
  REF_A="$SPEC_A"
  REF_Q="$SPEC_Q"
  parse_spec "$NEW_SPEC" "--new"
  NEW_T="$SPEC_T"
  NEW_A="$SPEC_A"
  NEW_Q="$SPEC_Q"
  if [ "$HAS_SEED" -eq 1 ]; then
    parse_single_seed "$SEED_OPT"
  elif [ "$HAS_SEEDS" -eq 1 ]; then
    parse_seeds "$SEEDS_OPT"
  else
    SEED_LO=1
    SEED_HI=24
  fi
fi

if [ -n "${PION_PY3:-}" ]; then
  PY="$PION_PY3"
else
  PY="python3"
fi
command -v "$PY" >/dev/null 2>&1 || die2 "python3 interpreter not found: $PY"

if [ -n "${CC:-}" ]; then
  CC_BIN="$CC"
  command -v "$CC_BIN" >/dev/null 2>&1 || die2 "C compiler not found: $CC_BIN"
else
  if command -v cc >/dev/null 2>&1; then
    CC_BIN="cc"
  elif command -v clang >/dev/null 2>&1; then
    CC_BIN="clang"
  elif command -v gcc >/dev/null 2>&1; then
    CC_BIN="gcc"
  else
    die2 "no C compiler found (tried cc, clang, gcc)"
  fi
fi

HOST_OS=$(uname -s)

OWN_OUT=0
OUT=""
ACTIVE_PIDS=()
ACTIVE_SEEDS=()

cleanup() {
  local rc=$?
  local pid
  for pid in ${ACTIVE_PIDS[@]+"${ACTIVE_PIDS[@]}"}; do
    if kill -0 "$pid" 2>/dev/null; then
      kill "$pid" 2>/dev/null || true
    fi
  done
  for pid in ${ACTIVE_PIDS[@]+"${ACTIVE_PIDS[@]}"}; do
    wait "$pid" 2>/dev/null || true
  done
  if [ "$OWN_OUT" -eq 1 ] && [ -n "$OUT" ] && [ -d "$OUT" ]; then
    rm -rf "$OUT"
  fi
  exit "$rc"
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if [ "$HAS_OUT" -eq 1 ]; then
  mkdir -p "$OUT_OPT" || die2 "failed to create output directory: $OUT_OPT"
  [ -d "$OUT_OPT" ] && [ -w "$OUT_OPT" ] || die2 "output directory is not writable: $OUT_OPT"
  OUT_BASE="${OUT_OPT%/}"
  OUT=$(mktemp -d "$OUT_BASE/run.XXXXXX") || die2 "failed to create run directory inside $OUT_OPT"
  echo "out: $OUT"
else
  TMPBASE="${TMPDIR:-/tmp}"
  TMPBASE="${TMPBASE%/}"
  OUT=$(mktemp -d "$TMPBASE/fuzz-qbe.XXXXXX") || die2 "mktemp -d failed"
  OWN_OUT=1
fi

TAB_C="$OUT/tab.c"
{
  echo '#include <stdint.h>'
  for ((i = 0; i < COUNT; i++)); do
    echo "extern int64_t f${i}(int64_t, int64_t, char *);"
  done
  printf 'int64_t (*tab[])(int64_t, int64_t, char *) = {'
  for ((i = 0; i < COUNT; i++)); do
    printf 'f%d,' "$i"
  done
  echo '};'
} > "$TAB_C" || die2 "failed to write $TAB_C"

compile_and_run_one() {
  local seed="$1"
  local dir="$2"
  local name="$3"
  local tgt="$4"
  local arch="$5"
  local qbe="$6"
  local kind="$7"
  local af=()
  local art rc
  if [ "$HOST_OS" = "Darwin" ]; then
    af=(-arch "$arch")
  fi
  if [ "$kind" = "obj" ]; then
    art="$dir/$name.o"
    if ! "$qbe" -t "$tgt" --obj -o "$art" "$dir/x.ssa" 2> "$dir/$name.err"; then
      echo "seed $seed $name: qbe --obj failed: $(head -c 240 "$dir/$name.err")"
      return 2
    fi
    if [ ! -s "$art" ]; then
      echo "seed $seed $name: qbe --obj produced no output"
      return 2
    fi
  else
    art="$dir/$name.s"
    if ! "$qbe" -t "$tgt" -o "$art" "$dir/x.ssa" 2> "$dir/$name.err"; then
      echo "seed $seed $name: qbe failed: $(head -c 240 "$dir/$name.err")"
      return 2
    fi
    if [ ! -s "$art" ]; then
      echo "seed $seed $name: qbe produced no output"
      return 2
    fi
  fi
  if ! "$CC_BIN" -w -O1 ${af[@]+"${af[@]}"} -DNF="$COUNT" -o "$dir/$name" "$DRV" "$TAB_C" "$art" 2> "$dir/$name.err"; then
    echo "seed $seed $name: link failed: $(head -c 300 "$dir/$name.err")"
    return 2
  fi
  if [ ! -x "$dir/$name" ]; then
    echo "seed $seed $name: linker produced no executable"
    return 2
  fi
  if "$dir/$name" > "$dir/$name.out" 2> "$dir/$name.err"; then
    :
  else
    rc=$?
    echo "seed $seed $name: run exited $rc: $(head -c 240 "$dir/$name.err")"
    return 2
  fi
  if [ ! -s "$dir/$name.out" ]; then
    echo "seed $seed $name: binary produced no output"
    return 2
  fi
  return 0
}

check_out_format() {
  local path="$1"
  awk -v expected="$COUNT" '
    NF != 2 || $1 != (NR - 1) || length($2) != 32 || $2 !~ /^[0-9a-f]+$/ { bad = 1; exit 1 }
    END { if (bad || NR != expected) exit 1 }
  ' "$path"
}

run_seed() {
  local seed="$1"
  local dir="$OUT/s$seed"
  local info nwrong first_k first_ref first_new
  mkdir "$dir" || { echo "seed $seed: mkdir failed"; return 2; }
  if ! "$PY" -I "$GEN" "$seed" "$COUNT" "$dir/x.ssa" 2> "$dir/gen.err"; then
    echo "seed $seed: generator failed: $(head -c 240 "$dir/gen.err")"
    return 2
  fi
  if [ ! -s "$dir/x.ssa" ]; then
    echo "seed $seed: generator produced no output"
    return 2
  fi
  compile_and_run_one "$seed" "$dir" "ref" "$REF_T" "$REF_A" "$REF_Q" "$REF_KIND" || return 2
  compile_and_run_one "$seed" "$dir" "new" "$NEW_T" "$NEW_A" "$NEW_Q" "$NEW_KIND" || return 2
  if ! check_out_format "$dir/ref.out" || ! check_out_format "$dir/new.out"; then
    echo "seed $seed: unexpected or truncated output format (expected $COUNT lines of '<k> <32-hex>')"
    return 2
  fi
  if cmp -s "$dir/ref.out" "$dir/new.out"; then
    echo "seed $seed: $COUNT functions, 0 wrong"
    return 0
  fi
  info=$(awk '
    NR == FNR { r[NR] = $0; rk[NR] = $1; rh[NR] = $2; next }
    {
      if ($1 != rk[FNR]) { bad = 1; exit }
      if ($0 != r[FNR]) {
        c++
        if (first == "") { first = $1; fr = rh[FNR]; fn = $2 }
      }
    }
    END {
      if (bad || c == 0) print "ERR"
      else printf "%d %s %s %s\n", c, first, fr, fn
    }
  ' "$dir/ref.out" "$dir/new.out")
  if [ -z "$info" ] || [ "$info" = "ERR" ]; then
    echo "seed $seed: failed to parse output diff"
    return 2
  fi
  IFS=' ' read -r nwrong first_k first_ref first_new <<< "$info"
  if ! printf '%s %s %s %s\n' "$nwrong" "$first_k" "$first_ref" "$first_new" > "$OUT/s$seed.diff"; then
    echo "seed $seed: failed to write diff summary"
    return 2
  fi
  echo "seed $seed: $COUNT functions, $nwrong wrong: f${first_k} (ref=${first_ref} new=${first_new})"
  return 1
}

wait_batch() {
  local idx pid sd wrc
  for ((idx = 0; idx < ${#ACTIVE_PIDS[@]}; idx++)); do
    pid="${ACTIVE_PIDS[$idx]}"
    sd="${ACTIVE_SEEDS[$idx]}"
    if wait "$pid"; then
      wrc=0
    else
      wrc=$?
    fi
    printf '%s\n' "$wrc" > "$OUT/.wait.$sd" || die2 "seed $sd: failed to record wait status"
  done
  ACTIVE_PIDS=()
  ACTIVE_SEEDS=()
}

batch_count=0
for ((s = SEED_LO; s <= SEED_HI; s++)); do
  (
    trap - EXIT INT TERM
    set +e
    if run_seed "$s"; then
      rc=0
    else
      rc=$?
    fi
    if ! printf '%s\n' "$rc" > "$OUT/s$s.rc"; then
      exit 2
    fi
    exit "$rc"
  ) > "$OUT/s$s.log" 2>&1 &
  ACTIVE_PIDS+=("$!")
  ACTIVE_SEEDS+=("$s")
  batch_count=$((batch_count + 1))
  if [ "$batch_count" -ge "$JOBS" ]; then
    wait_batch
    batch_count=0
  fi
done
if [ "${#ACTIVE_PIDS[@]}" -gt 0 ]; then
  wait_batch
fi

nseeds=0
err_seeds=0
bad_seeds=0
wrong_total=0
first_diff=""

for ((s = SEED_LO; s <= SEED_HI; s++)); do
  nseeds=$((nseeds + 1))
  if [ -f "$OUT/s$s.log" ]; then
    cat "$OUT/s$s.log"
  fi
  rc=""
  wrc=""
  if [ -f "$OUT/s$s.rc" ]; then
    rc=$(cat "$OUT/s$s.rc")
  fi
  if [ -f "$OUT/.wait.$s" ]; then
    wrc=$(cat "$OUT/.wait.$s")
  fi
  if [ "$rc" = "0" ] && [ "$wrc" = "0" ]; then
    :
  elif [ "$rc" = "1" ] && [ "$wrc" = "1" ] && [ -s "$OUT/s$s.diff" ]; then
    bad_seeds=$((bad_seeds + 1))
    IFS=' ' read -r nwrong first_k first_ref first_new < "$OUT/s$s.diff"
    wrong_total=$((wrong_total + nwrong))
    if [ -z "$first_diff" ]; then
      first_diff="seed $s f${first_k} (ref=${first_ref} new=${first_new})"
    fi
  else
    err_seeds=$((err_seeds + 1))
  fi
done

total=$((nseeds * COUNT))
if [ "$err_seeds" -gt 0 ]; then
  echo "fuzz-qbe ($MODE): ERROR ($err_seeds/$nseeds seed(s) errored)" >&2
  exit 2
fi
if [ "$bad_seeds" -gt 0 ]; then
  echo "fuzz-qbe ($MODE): FAIL ($wrong_total/$total wrong across $bad_seeds/$nseeds seed(s); first: $first_diff)"
  exit 1
fi
echo "fuzz-qbe ($MODE): OK ($nseeds seeds x $COUNT = $total functions, 0 wrong)"
exit 0
