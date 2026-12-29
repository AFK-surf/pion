#!/bin/sh
set -eu
unset PION_LINUX_SSA PION_SEED_STATUS_FILE PION_STAGE0_BIN PION_STAGE0_SSA PION_STAGE0_ONLY

# Persistent regression tests for bootstrap seed cache fallback across:
#   - scripts/bootstrap.sh (Stage 0 + Stage 1, PION_STAGE0_BIN, PION_STAGE0_ONLY)
#   - scripts/test-linux.sh (Stage 0 + --version + Stage 3, stage_obj_sha, out/stage2.ssa priority, fail-open status file)
#   - scripts/test-windows.sh (Stage 0 + --version + check + Stage 3)
#
# Extracts the exact live sections from each script (anchored by unique markers)
# and executes them under isolated temp directories with stub qbe/cc/file/pionc.

ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
TMP_BASE=$(mktemp -d "${TMPDIR:-/tmp}/pion_seed_cache_e2e.XXXXXX")
trap 'rm -rf "$TMP_BASE"' EXIT

PASS=0
FAIL=0

pass() {
  PASS=$((PASS + 1))
  printf 'PASS: %s\n' "$1"
}

fail() {
  FAIL=$((FAIL + 1))
  printf 'FAIL: %s\n' "$1" >&2
}

extract_range() {
  _src="$1"
  _start="$2"
  _end="$3"
  _out="$4"
  python3 - "$_src" "$_start" "$_end" "$_out" <<'PY'
import sys

src, start_pat, end_pat, out = sys.argv[1:5]
with open(src, "r", encoding="utf-8") as f:
    lines = f.readlines()

start_idx = [i for i, l in enumerate(lines) if start_pat in l]
if len(start_idx) != 1:
    raise SystemExit(f"{src}: expected 1 match for start {start_pat!r}, got {len(start_idx)}")
s = start_idx[0]
end_idx = [i for i in range(s + 1, len(lines)) if end_pat in lines[i]]
if not end_idx:
    raise SystemExit(f"{src}: no match after line {s + 1} for end {end_pat!r}")
e = end_idx[0]
with open(out, "w", encoding="utf-8") as f:
    f.writelines(lines[s:e])
PY
}

# Build shared stub compiler generator used by stub cc scripts.
# The generated executable reads $SCENARIO_CFG (key=value lines), logs calls to
# $CALL_LOG, and behaves according to its embedded SEED_TAG (CACHE, REPO, STAGE2,
# EXPLICIT, S1, S2, S3, S4, S5).
write_stub_cc() {
  _path="$1"
  cat > "$_path" <<'EOF'
#!/bin/sh
set -eu
out=""
in=""
prev=""
for a in "$@"; do
  if [ "$prev" = "-o" ]; then
    out="$a"
    prev=""
    continue
  fi
  case "$a" in
    -o) prev="-o" ;;
    *.o|*.s) in="$a" ;;
  esac
done
[ -n "$out" ] || { echo "stub_cc: missing -o" >&2; exit 2; }
tag="UNKNOWN"
if [ -n "$in" ] && [ -f "$in" ]; then
  tag=$(cat "$in")
fi
if [ -n "${STUB_CC_LOG:-}" ]; then
  printf 'cc out=%s tag=%s\n' "$out" "$tag" >> "$STUB_CC_LOG"
fi
if [ "${STUB_CC_FAIL_TAG:-}" = "$tag" ]; then
  echo "stub_cc: injected failure for $tag" >&2
  exit 17
fi
cat > "$out" <<PIONC_EOF
#!/bin/sh
set -eu
SELF_TAG="$tag"
CALL_LOG="\${STUB_CALL_LOG:-/dev/null}"
printf 'pionc tag=%s cmd=%s cas=%s\n' "\$SELF_TAG" "\${1:-}" "\${PION_CACHE_DIR:-}" >> "\$CALL_LOG"
cmd="\${1:-}"
case "\$cmd" in
  --version)
    if [ "\${STUB_FAIL_VERSION_TAG:-}" = "\$SELF_TAG" ]; then
      echo "stub pionc: injected --version failure for \$SELF_TAG" >&2
      exit 31
    fi
    echo "pionc stub (amd64_win, tag=\$SELF_TAG)"
    exit 0
    ;;
  check)
    if [ "\${STUB_FAIL_CHECK_TAG:-}" = "\$SELF_TAG" ]; then
      echo "stub pionc: injected check failure for \$SELF_TAG" >&2
      exit 32
    fi
    echo '{"ok":true,"diagnostics":[]}'
    exit 0
    ;;
  build)
    emit=""
    bin=""
    prev=""
    shift
    while [ \$# -gt 0 ]; do
      case "\$1" in
        --emit-ssa) emit="\$2"; shift 2 ;;
        -o) bin="\$2"; shift 2 ;;
        *) shift ;;
      esac
    done
    if [ "\${STUB_FAIL_BUILD_TAG:-}" = "\$SELF_TAG" ]; then
      [ -n "\$emit" ] && printf 'PARTIAL_BAD_SSA_%s\n' "\$SELF_TAG" > "\$emit"
      [ -n "\$bin" ] && printf 'PARTIAL_BAD_BIN_%s\n' "\$SELF_TAG" > "\$bin"
      if [ -n "\${PION_CACHE_DIR:-}" ]; then
        mkdir -p "\$PION_CACHE_DIR/obj"
        printf 'DIRTY_%s\n' "\$SELF_TAG" > "\$PION_CACHE_DIR/obj/dirty.o"
      fi
      echo "stub pionc: injected build failure (42) for \$SELF_TAG" >&2
      exit 42
    fi
    if [ "\${STUB_FAIL_BUILD_REPO:-0}" = "1" ] && [ "\$SELF_TAG" = "REPO" ]; then
      echo "stub pionc: injected repo build failure (9)" >&2
      exit 9
    fi
    if [ -n "\${PION_CACHE_DIR:-}" ]; then
      mkdir -p "\$PION_CACHE_DIR/obj"
      printf 'OBJ_FIXED\n' > "\$PION_CACHE_DIR/obj/unit.o"
    fi
    next_tag="NEXT"
    case "\$SELF_TAG" in
      CACHE|REPO|STAGE2|EXPLICIT) next_tag="S_FIRST" ;;
      S_FIRST) next_tag="S_SECOND" ;;
      *) next_tag="S_FIXED" ;;
    esac
    if [ -n "\$emit" ]; then
      if [ "\${STUB_DIVERGE_STAGE1:-0}" = "1" ] && [ "\$SELF_TAG" = "S_FIRST" ]; then
        printf 'SSA_STAGE_DIVERGE\n' > "\$emit"
      else
        printf 'SSA_FIXED_%s\n' "\${STUB_SSA_KIND:-OK}" > "\$emit"
      fi
    fi
    if [ -n "\$bin" ]; then
      sed "s/^SELF_TAG=.*/SELF_TAG=\"\$next_tag\"/" "\$0" > "\$bin"
      chmod +x "\$bin"
    fi
    exit 0
    ;;
  *)
    echo "stub pionc: unexpected cmd \$cmd" >&2
    exit 2
    ;;
esac
PIONC_EOF
chmod +x "$out"
EOF
  chmod +x "$_path"
}

write_stub_qbe() {
  _path="$1"
  cat > "$_path" <<'EOF'
#!/bin/sh
set -eu
out=""
ssa=""
prev=""
for a in "$@"; do
  if [ "$prev" = "-o" ]; then
    out="$a"
    prev=""
    continue
  fi
  case "$a" in
    -o) prev="-o" ;;
    -t|--macos-ver) prev="skip" ;;
    --obj|-K) ;;
    *)
      if [ "$prev" = "skip" ]; then
        prev=""
      else
        ssa="$a"
      fi
      ;;
  esac
done
tag=$(cat "$ssa")
if [ -n "${STUB_QBE_LOG:-}" ]; then
  printf 'qbe out=%s tag=%s\n' "$out" "$tag" >> "$STUB_QBE_LOG"
fi
if [ "${STUB_QBE_FAIL_TAG:-}" = "$tag" ]; then
  echo "stub_qbe: injected failure for $tag" >&2
  exit 13
fi
printf '%s\n' "$tag" > "$out"
EOF
  chmod +x "$_path"
}

write_stub_file() {
  _path="$1"
  cat > "$_path" <<'EOF'
#!/bin/sh
echo "$1: ELF 64-bit LSB relocatable, x86-64"
EOF
  chmod +x "$_path"
}

setup_common_repo() {
  _dir="$1"
  mkdir -p "$_dir/bootstrap" "$_dir/out" "$_dir/tmp" "$_dir/bin" "$_dir/scripts" \
    "$_dir/compiler/src/core" "$_dir/compiler/src/cli" "$_dir/tests/frontend"
  printf 'REPO\n' | gzip -n -c > "$_dir/bootstrap/pionc-seed.ssa.gz"
  printf 'CACHE\n' | gzip -n -c > "$_dir/tmp/cache-seed.ssa.gz"
  printf 'CACHE\n' > "$_dir/tmp/cache-seed.ssa"
  touch "$_dir/out/libpionrt.a" "$_dir/out/libpionrt_cli.a" "$_dir/out/libpionrt_simd.a"
  touch "$_dir/tests/frontend/ok_full.pion"
  write_stub_qbe "$_dir/out/qbe"
  cp "$_dir/out/qbe" "$_dir/out/qbe.exe"
  chmod +x "$_dir/out/qbe" "$_dir/out/qbe.exe"
  write_stub_cc "$_dir/bin/fake_cc"
  write_stub_file "$_dir/bin/file"
  cat > "$_dir/scripts/macos-version.sh" <<'EOF'
#!/bin/sh
echo "15.0"
EOF
  chmod +x "$_dir/scripts/macos-version.sh"
}

# Pre-extract live slices once.
BS_SLICE="$TMP_BASE/bootstrap_slice.sh"
LN_SLICE="$TMP_BASE/linux_slice.sh"
WN_SLICE="$TMP_BASE/windows_slice.sh"
extract_range "$ROOT_DIR/scripts/bootstrap.sh" \
  '=== [2/9] Stage 0: Bootstrap Seed' \
  '=== [4/9] Stage 2:' \
  "$BS_SLICE"
extract_range "$ROOT_DIR/scripts/test-linux.sh" \
  '=== [5/6] Native Linux' \
  '# [6/6] must test the compiler built from this tree' \
  "$LN_SLICE"
extract_range "$ROOT_DIR/scripts/test-windows.sh" \
  'build_win_stage0() {' \
  'cp "$TMP_DIR/pionc_win_s4.exe" "$OUT_DIR/pionc_win.exe"' \
  "$WN_SLICE"

run_bootstrap_case() {
  _name="$1"
  shift
  _d="$TMP_BASE/bs_$_name"
  setup_common_repo "$_d"
  _log="$_d/calls.log"
  _qlog="$_d/qbe.log"
  _out="$_d/output.log"
  _harness="$_d/run.sh"
  cat > "$_harness" <<EOF
#!/bin/sh
set -eu
ROOT_DIR="$_d"
COMPILER_DIR="\$ROOT_DIR/compiler"
OUT_DIR="\$ROOT_DIR/out"
TMP_DIR="\$ROOT_DIR/tmp"
PION_QBE="\$OUT_DIR/qbe"
PION_RT_LIB="\$OUT_DIR/libpionrt.a"
PION_RT_CLI_LIB="\$OUT_DIR/libpionrt_cli.a"
PION_RT_SIMD_LIB="\$OUT_DIR/libpionrt_simd.a"
CC="\$ROOT_DIR/bin/fake_cc"
now_ms() { echo 1000; }
EOF
  cat "$BS_SLICE" >> "$_harness"
  _rc=0
  env STUB_CALL_LOG="$_log" STUB_QBE_LOG="$_qlog" "$@" sh "$_harness" > "$_out" 2>&1 || _rc=$?
  LAST_DIR="$_d"
  LAST_RC="$_rc"
  LAST_LOG="$_log"
  LAST_QLOG="$_qlog"
  LAST_OUT="$_out"
}

run_linux_case() {
  _name="$1"
  shift
  _d="$TMP_BASE/ln_$_name"
  setup_common_repo "$_d"
  _log="$_d/calls.log"
  _qlog="$_d/qbe.log"
  _out="$_d/output.log"
  _harness="$_d/run.sh"
  cat > "$_harness" <<EOF
#!/bin/sh
set -eu
ROOT_DIR="$_d"
OUT_DIR="\$ROOT_DIR/out"
TMP_DIR="\$ROOT_DIR/tmp"
CC="\$ROOT_DIR/bin/fake_cc"
ORIG_PATH="\$ROOT_DIR/bin:\$PATH"
PATH="\$ROOT_DIR/bin:\$PATH"
LINUX_TARGET="amd64_sysv"
LINUX_ARCH_LABEL="x86_64"
EXPECTED_OBJ_FILE="ELF 64-bit LSB relocatable, x86-64"
USE_DIRECT_OBJ=1
CONTRACT_PID=""
PION_QBE_CROSS_CHECK=0
now_ms() { echo 1000; }
build_join() { :; }
bg_start() { _bg_log="\$1"; shift; "\$@" > "\$_bg_log" 2>&1 & BG_PID="\$!"; }
EOF
  cat "$LN_SLICE" >> "$_harness"
  cat >> "$_harness" <<'EOF'
if [ -n "${FP_ASM_PID:-}" ]; then wait "$FP_ASM_PID"; fi
EOF
  _rc=0
  env STUB_CALL_LOG="$_log" STUB_QBE_LOG="$_qlog" "$@" sh "$_harness" > "$_out" 2>&1 || _rc=$?
  LAST_DIR="$_d"
  LAST_RC="$_rc"
  LAST_LOG="$_log"
  LAST_QLOG="$_qlog"
  LAST_OUT="$_out"
}

run_windows_case() {
  _name="$1"
  shift
  _d="$TMP_BASE/wn_$_name"
  setup_common_repo "$_d"
  _log="$_d/calls.log"
  _qlog="$_d/qbe.log"
  _out="$_d/output.log"
  _harness="$_d/run.sh"
  cat > "$_harness" <<EOF
#!/bin/sh
set -eu
ROOT_DIR="$_d"
OUT_DIR="\$ROOT_DIR/out"
TMP_DIR="\$ROOT_DIR/tmp"
CC="\$ROOT_DIR/bin/fake_cc"
WIN_ARCH="x86_64"
WIN_QBE_T="amd64_win"
GATE_MS=1000
gate_clock() { GATE_MS=\$((GATE_MS + 10)); }
seg_mark() { :; }
bg_task() { :; }
SEED_SSA="\$TMP_DIR/seed-active.ssa"
if [ -n "\${PION_STAGE0_SSA:-}" ]; then
  case "\$PION_STAGE0_SSA" in
    *.gz) gzip -dc "\$PION_STAGE0_SSA" > "\$SEED_SSA" ;;
    *) cp "\$PION_STAGE0_SSA" "\$SEED_SSA" ;;
  esac
  USED_STAGE0_OVERRIDE=1
else
  gzip -dc "\$ROOT_DIR/bootstrap/pionc-seed.ssa.gz" > "\$SEED_SSA"
  USED_STAGE0_OVERRIDE=0
fi
EOF
  cat "$WN_SLICE" >> "$_harness"
  _rc=0
  env STUB_CALL_LOG="$_log" STUB_QBE_LOG="$_qlog" "$@" sh "$_harness" > "$_out" 2>&1 || _rc=$?
  LAST_DIR="$_d"
  LAST_RC="$_rc"
  LAST_LOG="$_log"
  LAST_QLOG="$_qlog"
  LAST_OUT="$_out"
}

# --- bootstrap.sh cases ---

run_bootstrap_case s1_42_fallback \
  PION_STAGE0_SSA="$TMP_BASE/bs_s1_42_fallback/tmp/cache-seed.ssa.gz" \
  STUB_FAIL_BUILD_TAG="CACHE"
if [ "$LAST_RC" -eq 0 ] &&
   grep -q 'WARN: Stage 0/1 bootstrap failed' "$LAST_OUT" &&
   grep -q 'tag=CACHE cmd=build cas=.*/cas_stage1$' "$LAST_LOG" &&
   grep -q 'tag=REPO cmd=build cas=.*/cas_stage1_fallback$' "$LAST_LOG" &&
   [ ! -e "$LAST_DIR/tmp/cas_stage1/obj/dirty.o" ] &&
   [ ! -e "$LAST_DIR/tmp/cas_stage1_fallback/obj/dirty.o" ] &&
   grep -q '^SSA_FIXED_OK$' "$LAST_DIR/out/stage1.ssa"; then
  pass "bootstrap.sh: Stage 0 passes, Stage 1 exits 42 -> cleans half-baked outputs, fresh CAS, falls back to repo seed"
else
  cat "$LAST_OUT" >&2
  [ -f "$LAST_LOG" ] && cat "$LAST_LOG" >&2
  fail "bootstrap.sh: s1_42_fallback (rc=$LAST_RC)"
fi

run_bootstrap_case s0_qbe_fallback \
  PION_STAGE0_SSA="$TMP_BASE/bs_s0_qbe_fallback/tmp/cache-seed.ssa.gz" \
  STUB_QBE_FAIL_TAG="CACHE"
if [ "$LAST_RC" -eq 0 ] &&
   grep -q 'WARN: Stage 0/1 bootstrap failed' "$LAST_OUT" &&
   grep -q 'tag=CACHE' "$LAST_QLOG" &&
   grep -q 'tag=REPO' "$LAST_QLOG" &&
   grep -q 'tag=REPO cmd=build' "$LAST_LOG"; then
  pass "bootstrap.sh: Stage 0 qbe fails on cache seed -> falls back to repo seed"
else
  cat "$LAST_OUT" >&2
  fail "bootstrap.sh: s0_qbe_fallback (rc=$LAST_RC)"
fi

run_bootstrap_case both_fail \
  PION_STAGE0_SSA="$TMP_BASE/bs_both_fail/tmp/cache-seed.ssa.gz" \
  STUB_FAIL_BUILD_TAG="CACHE" \
  STUB_FAIL_BUILD_REPO="1"
if [ "$LAST_RC" -ne 0 ] &&
   grep -q 'WARN: Stage 0/1 bootstrap failed' "$LAST_OUT" &&
   grep -q 'tag=REPO cmd=build' "$LAST_LOG"; then
  pass "bootstrap.sh: both cache seed and repo seed fail -> exits non-zero ($LAST_RC)"
else
  cat "$LAST_OUT" >&2
  fail "bootstrap.sh: both_fail (rc=$LAST_RC)"
fi

_exp_dir="$TMP_BASE/bs_explicit_bin"
setup_common_repo "$_exp_dir"
printf 'EXPLICIT\n' > "$_exp_dir/tmp/explicit.o"
"$_exp_dir/bin/fake_cc" -o "$_exp_dir/tmp/explicit_pionc" "$_exp_dir/tmp/explicit.o"
run_bootstrap_case explicit_bin_no_fallback \
  PION_STAGE0_BIN="$_exp_dir/tmp/explicit_pionc" \
  PION_STAGE0_SSA="$TMP_BASE/bs_explicit_bin_no_fallback/tmp/cache-seed.ssa.gz" \
  STUB_FAIL_BUILD_TAG="EXPLICIT"
if [ "$LAST_RC" -ne 0 ] &&
   ! grep -q 'falling back' "$LAST_OUT" &&
   ! grep -q 'tag=REPO' "$LAST_LOG"; then
  pass "bootstrap.sh: explicit PION_STAGE0_BIN failure does not fall back"
else
  cat "$LAST_OUT" >&2
  fail "bootstrap.sh: explicit_bin_no_fallback (rc=$LAST_RC)"
fi

run_bootstrap_case stage0_only_fallback \
  PION_STAGE0_ONLY="1" \
  PION_STAGE0_SSA="$TMP_BASE/bs_stage0_only_fallback/tmp/cache-seed.ssa.gz" \
  STUB_QBE_FAIL_TAG="CACHE"
if [ "$LAST_RC" -eq 0 ] &&
   grep -q 'WARN: Stage 0 build failed' "$LAST_OUT" &&
   grep -q 'tag=REPO' "$LAST_QLOG" &&
   [ ! -e "$LAST_LOG" ]; then
  pass "bootstrap.sh: PION_STAGE0_ONLY=1 falls back on Stage 0 and skips Stage 1"
else
  cat "$LAST_OUT" >&2
  fail "bootstrap.sh: stage0_only_fallback (rc=$LAST_RC)"
fi

# --- test-linux.sh cases ---

run_linux_case s3_42_fallback \
  PION_LINUX_SSA="$TMP_BASE/ln_s3_42_fallback/tmp/cache-seed.ssa.gz" \
  PION_SEED_STATUS_FILE="$TMP_BASE/ln_s3_42_fallback/tmp/seed-status.env" \
  STUB_FAIL_BUILD_TAG="CACHE"
if [ "$LAST_RC" -eq 0 ] &&
   grep -q 'WARN: Stage 0/3 bootstrap failed' "$LAST_OUT" &&
   grep -q 'tag=CACHE cmd=build cas=.*/cas_linux_s3$' "$LAST_LOG" &&
   grep -q 'tag=REPO cmd=build cas=.*/cas_linux_s3_fallback$' "$LAST_LOG" &&
   [ ! -e "$LAST_DIR/tmp/cas_linux_s3/obj/dirty.o" ] &&
   [ ! -e "$LAST_DIR/tmp/cas_linux_s3_fallback/obj/dirty.o" ] &&
   grep -q '^used_override=0$' "$LAST_DIR/tmp/seed-status.env"; then
  pass "test-linux.sh: Stage 0 passes, Stage 3 exits 42 -> fresh CAS, stage_obj_sha, used_override=0"
else
  cat "$LAST_OUT" >&2
  [ -f "$LAST_LOG" ] && cat "$LAST_LOG" >&2
  [ -f "$LAST_DIR/tmp/seed-status.env" ] && cat "$LAST_DIR/tmp/seed-status.env" >&2
  fail "test-linux.sh: s3_42_fallback (rc=$LAST_RC)"
fi

run_linux_case version_fail_fallback \
  PION_LINUX_SSA="$TMP_BASE/ln_version_fail_fallback/tmp/cache-seed.ssa.gz" \
  PION_SEED_STATUS_FILE="$TMP_BASE/ln_version_fail_fallback/tmp/seed-status.env" \
  STUB_FAIL_VERSION_TAG="CACHE"
if [ "$LAST_RC" -eq 0 ] &&
   grep -q 'WARN: Stage 0/3 bootstrap failed' "$LAST_OUT" &&
   grep -q 'tag=CACHE cmd=--version' "$LAST_LOG" &&
   grep -q 'tag=REPO cmd=--version' "$LAST_LOG" &&
   grep -q 'tag=REPO cmd=build cas=.*/cas_linux_s3_fallback$' "$LAST_LOG" &&
   grep -q '^used_override=0$' "$LAST_DIR/tmp/seed-status.env"; then
  pass "test-linux.sh: --version fails on cache seed -> falls back to repo seed"
else
  cat "$LAST_OUT" >&2
  [ -f "$LAST_LOG" ] && cat "$LAST_LOG" >&2
  fail "test-linux.sh: version_fail_fallback (rc=$LAST_RC)"
fi

run_linux_case both_fail \
  PION_LINUX_SSA="$TMP_BASE/ln_both_fail/tmp/cache-seed.ssa.gz" \
  STUB_FAIL_BUILD_TAG="CACHE" \
  STUB_FAIL_BUILD_REPO="1"
if [ "$LAST_RC" -ne 0 ] &&
   grep -q 'WARN: Stage 0/3 bootstrap failed' "$LAST_OUT" &&
   grep -q 'tag=REPO cmd=build' "$LAST_LOG"; then
  pass "test-linux.sh: both cache seed and repo seed fail -> exits non-zero ($LAST_RC)"
else
  cat "$LAST_OUT" >&2
  fail "test-linux.sh: both_fail (rc=$LAST_RC)"
fi

_s2_dir="$TMP_BASE/ln_stage2_priority"
setup_common_repo "$_s2_dir"
printf 'STAGE2\n' > "$_s2_dir/out/stage2.ssa"
_s2_log="$_s2_dir/calls.log"
_s2_qlog="$_s2_dir/qbe.log"
_s2_out="$_s2_dir/output.log"
_s2_harness="$_s2_dir/run.sh"
cat > "$_s2_harness" <<EOF
#!/bin/sh
set -eu
ROOT_DIR="$_s2_dir"
OUT_DIR="\$ROOT_DIR/out"
TMP_DIR="\$ROOT_DIR/tmp"
CC="\$ROOT_DIR/bin/fake_cc"
ORIG_PATH="\$ROOT_DIR/bin:\$PATH"
PATH="\$ROOT_DIR/bin:\$PATH"
LINUX_TARGET="amd64_sysv"
LINUX_ARCH_LABEL="x86_64"
EXPECTED_OBJ_FILE="ELF 64-bit LSB relocatable, x86-64"
USE_DIRECT_OBJ=1
CONTRACT_PID=""
PION_QBE_CROSS_CHECK=0
now_ms() { echo 1000; }
build_join() { :; }
bg_start() { _bg_log="\$1"; shift; "\$@" > "\$_bg_log" 2>&1 & BG_PID="\$!"; }
EOF
cat "$LN_SLICE" >> "$_s2_harness"
printf 'if [ -n "${FP_ASM_PID:-}" ]; then wait "$FP_ASM_PID"; fi\n' >> "$_s2_harness"
_s2_rc=0
env STUB_CALL_LOG="$_s2_log" STUB_QBE_LOG="$_s2_qlog" sh "$_s2_harness" > "$_s2_out" 2>&1 || _s2_rc=$?
if [ "$_s2_rc" -eq 0 ] &&
   grep -q 'tag=STAGE2' "$_s2_qlog" &&
   ! grep -q 'tag=REPO' "$_s2_qlog"; then
  pass "test-linux.sh: no override preserves local out/stage2.ssa priority"
else
  cat "$_s2_out" >&2
  fail "test-linux.sh: stage2_priority (rc=$_s2_rc)"
fi

run_linux_case status_write_fail_open \
  PION_LINUX_SSA="$TMP_BASE/ln_status_write_fail_open/tmp/cache-seed.ssa.gz" \
  PION_SEED_STATUS_FILE="$TMP_BASE/ln_status_write_fail_open/no_such_dir/seed-status.env"
if [ "$LAST_RC" -eq 0 ] &&
   grep -q 'WARN: failed to write PION_SEED_STATUS_FILE' "$LAST_OUT"; then
  pass "test-linux.sh: unwritable PION_SEED_STATUS_FILE is fail-open"
else
  cat "$LAST_OUT" >&2
  fail "test-linux.sh: status_write_fail_open (rc=$LAST_RC)"
fi

# --- test-windows.sh cases ---

run_windows_case s3_42_fallback \
  PION_STAGE0_SSA="$TMP_BASE/wn_s3_42_fallback/tmp/cache-seed.ssa.gz" \
  STUB_FAIL_BUILD_TAG="CACHE"
if [ "$LAST_RC" -eq 0 ] &&
   grep -q 'WARN: Stage 0/3 bootstrap failed' "$LAST_OUT" &&
   grep -q 'tag=CACHE cmd=build cas=.*/cas_win_s3$' "$LAST_LOG" &&
   grep -q 'tag=REPO cmd=build cas=.*/cas_win_s3_fallback$' "$LAST_LOG" &&
   [ ! -e "$LAST_DIR/tmp/cas_win_s3/obj/dirty.o" ] &&
   [ ! -e "$LAST_DIR/tmp/cas_win_s3_fallback/obj/dirty.o" ] &&
   [ -s "$LAST_DIR/tmp/win_stage3.ssa" ]; then
  pass "test-windows.sh: Stage 0 passes, Stage 3 exits 42 -> fresh CAS, falls back to repo seed"
else
  cat "$LAST_OUT" >&2
  [ -f "$LAST_LOG" ] && cat "$LAST_LOG" >&2
  fail "test-windows.sh: s3_42_fallback (rc=$LAST_RC)"
fi

run_windows_case version_fail_fallback \
  PION_STAGE0_SSA="$TMP_BASE/wn_version_fail_fallback/tmp/cache-seed.ssa.gz" \
  STUB_FAIL_VERSION_TAG="CACHE"
if [ "$LAST_RC" -eq 0 ] &&
   grep -q 'WARN: Stage 0/3 bootstrap failed' "$LAST_OUT" &&
   grep -q 'tag=CACHE cmd=--version' "$LAST_LOG" &&
   grep -q 'tag=REPO cmd=--version' "$LAST_LOG" &&
   grep -q 'tag=REPO cmd=build cas=.*/cas_win_s3_fallback$' "$LAST_LOG"; then
  pass "test-windows.sh: --version fails on cache seed -> falls back to repo seed"
else
  cat "$LAST_OUT" >&2
  [ -f "$LAST_LOG" ] && cat "$LAST_LOG" >&2
  fail "test-windows.sh: version_fail_fallback (rc=$LAST_RC)"
fi

run_windows_case check_fail_fallback \
  PION_STAGE0_SSA="$TMP_BASE/wn_check_fail_fallback/tmp/cache-seed.ssa.gz" \
  STUB_FAIL_CHECK_TAG="CACHE"
if [ "$LAST_RC" -eq 0 ] &&
   grep -q 'WARN: Stage 0/3 bootstrap failed' "$LAST_OUT" &&
   grep -q 'tag=CACHE cmd=check' "$LAST_LOG" &&
   grep -q 'tag=REPO cmd=check' "$LAST_LOG" &&
   grep -q 'tag=REPO cmd=build cas=.*/cas_win_s3_fallback$' "$LAST_LOG"; then
  pass "test-windows.sh: check fails on cache seed -> falls back to repo seed"
else
  cat "$LAST_OUT" >&2
  [ -f "$LAST_LOG" ] && cat "$LAST_LOG" >&2
  fail "test-windows.sh: check_fail_fallback (rc=$LAST_RC)"
fi

run_windows_case both_fail \
  PION_STAGE0_SSA="$TMP_BASE/wn_both_fail/tmp/cache-seed.ssa.gz" \
  STUB_FAIL_BUILD_TAG="CACHE" \
  STUB_FAIL_BUILD_REPO="1"
if [ "$LAST_RC" -ne 0 ] &&
   grep -q 'WARN: Stage 0/3 bootstrap failed' "$LAST_OUT" &&
   grep -q 'tag=REPO cmd=build' "$LAST_LOG"; then
  pass "test-windows.sh: both cache seed and repo seed fail -> exits non-zero ($LAST_RC)"
else
  cat "$LAST_OUT" >&2
  fail "test-windows.sh: both_fail (rc=$LAST_RC)"
fi

# Verify top-level unset protects both test assertions and outer status files
# when invoked inside a warm-cache CI environment.
if [ "${PION_SEED_CACHE_E2E_NESTED:-0}" != "1" ]; then
  _nest_dir="$TMP_BASE/inherited_env"
  mkdir -p "$_nest_dir"
  _nest_ssa="$_nest_dir/outer-seed.ssa.gz"
  _nest_status="$_nest_dir/outer-status.env"
  _nest_expected="$_nest_dir/outer-status.expected"
  _nest_bin="$_nest_dir/outer-pionc"
  _nest_out="$_nest_dir/nested.log"
  printf 'OUTER_CACHE\n' | gzip -n -c > "$_nest_ssa"
  printf 'SENTINEL\n' > "$_nest_status"
  cp "$_nest_status" "$_nest_expected"
  printf '#!/bin/sh\nexit 99\n' > "$_nest_bin"
  chmod +x "$_nest_bin"
  _nest_rc=0
  env \
    PION_SEED_CACHE_E2E_NESTED=1 \
    PION_LINUX_SSA="$_nest_ssa" \
    PION_SEED_STATUS_FILE="$_nest_status" \
    PION_STAGE0_BIN="$_nest_bin" \
    PION_STAGE0_SSA="$_nest_ssa" \
    PION_STAGE0_ONLY=1 \
    sh "$0" > "$_nest_out" 2>&1 || _nest_rc=$?
  if [ "$_nest_rc" -eq 0 ] &&
     cmp -s "$_nest_expected" "$_nest_status" &&
     grep -q '^PASS: test-linux.sh: no override preserves local out/stage2.ssa priority$' "$_nest_out" &&
     grep -q '^PASS: test-linux.sh: Stage 0 passes, Stage 3 exits 42' "$_nest_out"; then
    pass "run_e2e.sh: ignores inherited PION_* seed env vars and leaves outer sentinel untouched"
  else
    cat "$_nest_out" >&2
    [ -f "$_nest_status" ] && printf 'outer status: %s\n' "$(cat "$_nest_status")" >&2
    fail "run_e2e.sh: inherited_env (rc=$_nest_rc)"
  fi
fi

printf 'SUMMARY: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
