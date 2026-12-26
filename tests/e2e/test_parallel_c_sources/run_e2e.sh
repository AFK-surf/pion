#!/bin/sh
# `pionc test` compiles workspace `c_sources` (production `[link]` ones and the
# `[link.test]` ones of the packages under test) beside the needed packages
# (`--jobs N`, N > 1): the misses run in a `pionc --internal-cstub-runner`
# child started before the packages build, and are published after them.
#   1. Cold `--jobs 1` (in-process, after the packages) vs cold `--jobs 4`
#      (overlapped), in text mode, `--json` and `--no-run --json`: the same
#      stdout and `cstub_*` CAS objects, the compiler warning printed once in
#      text mode and never with `--json`.
#   2. Overlap proof (FIFO rendezvous, no timing): a compile is held open
#      while `pionc test` stands after the needed packages built.
#   3. Warm `--jobs 4`: every `c_source` a CAS hit, no compile.
#   4. A Pion type error and a `#error` c_source (text and `--json`): the Pion
#      error wins, not a byte of the C error reaches stdout or stderr, no
#      compiler left running, no staging directory left; `--json` stays JSON.
#   5. A broken `c_source` alone: the same error with `--jobs 1` and
#      `--jobs 4`, in text mode and `--json`.
#   6. A runner that leaves no result: the misses are compiled again
#      in-process in a fresh staging directory, the same results, the warning
#      printed once.
#   7. `--json` failures a shell between the runner and the compiler would
#      change: a C compiler that does not exist, and a failed compile writing
#      over 10 KB: the same JSON with `--jobs 1` and `--jobs 4`, nothing on
#      stderr.
set -eu
. "$(dirname -- "$0")/../lib.sh"

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  */*) PIONC="$(CDPATH= cd -- "$(dirname -- "$PIONC")" && pwd)/$(basename -- "$PIONC")" ;;
esac

TMP_DIR=$(mktemp -d)
# On any exit: kill the one background run not yet waited for (its exact pid;
# its runner then kills its own process group through the parent-death pipe),
# then remove the scratch directory.
CUR_BG_PID=""
cleanup() {
  if [ -n "$CUR_BG_PID" ]; then
    kill -9 "$CUR_BG_PID" 2>/dev/null || true
  fi
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

fail() {
  echo "FAIL (test_parallel_c_sources): $*" >&2
  exit 1
}

echo "=== E2E: pionc test c_sources overlapped with the needed packages ==="

# `cc` wrapper: one line per start and per exit of a real compile (`-c`), the
# pids of the wrapper and the compiler, and the `-o` directory of `heavy.c`.
# With CSTUB_GATE set, the compile of `heavy.c` reports on
# `$CSTUB_GATE/cc_ready.fifo` and waits on `cc_release.fifo`; with
# CSTUB_ERR_GATE set, the compile of `small_b.c` reports its exit code on
# `$CSTUB_ERR_GATE/err_done.fifo`.
REAL_CC="$(command -v "${CC:-cc}")"
WRAP="$TMP_DIR/cc_wrap"
wf > "$WRAP" <<EOF
#!/bin/sh
is_c=0
heavy=0
smallb=0
prev=""
out=""
for a in "\$@"; do
  case "\$a" in
    -c) is_c=1 ;;
    */heavy.c) heavy=1 ;;
    */small_b.c) smallb=1 ;;
  esac
  [ "\$prev" = "-o" ] && out="\$a"
  prev="\$a"
done
if [ "\$is_c" = 1 ]; then
  echo start >> "$TMP_DIR/cc.log"
  echo "pid \$\$" >> "$TMP_DIR/cc.log"
  [ "\$heavy" = 1 ] && echo "out heavy \$(dirname "\$out")" >> "$TMP_DIR/cc.log"
  if [ "\$heavy" = 1 ] && [ -n "\${CSTUB_GATE:-}" ]; then
    echo started > "\$CSTUB_GATE/cc_ready.fifo"
    read _go < "\$CSTUB_GATE/cc_release.fifo"
  fi
fi
"$REAL_CC" "\$@" &
ccpid=\$!
if [ "\$is_c" = 1 ]; then
  echo "pid \$ccpid" >> "$TMP_DIR/cc.log"
fi
wait \$ccpid
rc=\$?
if [ "\$is_c" = 1 ]; then
  echo end >> "$TMP_DIR/cc.log"
  if [ "\$smallb" = 1 ] && [ -n "\${CSTUB_ERR_GATE:-}" ]; then
    echo "\$rc" > "\$CSTUB_ERR_GATE/err_done.fifo"
  fi
fi
exit \$rc
EOF
chmod +x "$WRAP"
export CC="$WRAP"

# cnat: 3 production c_sources. mid: 1 production c_source and 1 `[link.test]`
# one. app: tests through both (so mid and cnat are built as needed packages).
WS="$TMP_DIR/ws"
mkdir -p "$WS/cnat/src" "$WS/cnat/csrc" "$WS/mid/src" "$WS/mid/csrc" "$WS/app/src"
wf > "$WS/pion.toml" <<'EOF'
[workspace]
members = ["cnat", "mid", "app"]
EOF
wf > "$WS/cnat/pion.toml" <<'EOF'
[package]
name = "cnat"
version = "0.1.0"

[link]
c_sources = ["csrc/small_a.c", "csrc/heavy.c", "csrc/small_b.c"]
cc_flags = ["-O2"]
EOF
wf > "$WS/cnat/csrc/small_a.c" <<'EOF'
#include <stdint.h>
#warning W_MARKER
int64_t pc_small_a(int64_t x) { return x * 3 + 1; }
EOF
wf > "$WS/cnat/csrc/small_b.c" <<'EOF'
#include <stdint.h>
int64_t pc_small_b(int64_t x) { return x ^ 0x5a5a; }
EOF
# The largest source, so it is scheduled first.
python3 -S - "$WS/cnat/csrc/heavy.c" <<'PY'
import sys
n = 12
with open(sys.argv[1], "w") as f:
    f.write("#include <stdint.h>\n")
    for i in range(n):
        f.write(
            f"static int64_t h{i}(int64_t x) {{ int64_t s = {i}; "
            f"for (int k = 0; k < (int)(x & 15); k++) {{ s = s * 31 + (x >> (k & 7)) + {i}; "
            f"if (s & 1) s ^= {i * 7 + 3}; }} return s; }}\n"
        )
    f.write("int64_t pc_heavy(int64_t x) { int64_t s = 0;\n")
    for i in range(n):
        f.write(f"  s += h{i}(x + {i});\n")
    f.write("  return s; }\n")
PY
wf > "$WS/cnat/src/lib.pion" <<'EOF'
extern "C" fn pc_small_a(x : Int64) -> Int64
extern "C" fn pc_small_b(x : Int64) -> Int64
extern "C" fn pc_heavy(x : Int64) -> Int64

pub fn cnat_val(x : Int64) -> Int64 {
  unsafe { pc_small_a(x) } + unsafe { pc_small_b(x) } + unsafe { pc_heavy(x) }
}
EOF
wf > "$WS/cnat/src/lib_test.pion" <<'EOF'
test "cnat small" {
  if (unsafe { pc_small_a(2L) }) != 7L { panic("pc_small_a") }
}
EOF
wf > "$WS/mid/pion.toml" <<'EOF'
[package]
name = "mid"
version = "0.1.0"

[dependencies]
cnat = { path = "../cnat" }

[link]
c_sources = ["csrc/mid.c"]

[link.test]
c_sources = ["csrc/mid_shim.c"]
EOF
wf > "$WS/mid/csrc/mid.c" <<'EOF'
#include <stdint.h>
int64_t pc_mid(int64_t x) { return x + 1000; }
EOF
wf > "$WS/mid/csrc/mid_shim.c" <<'EOF'
#include <stdint.h>
int64_t pc_mid_shim(int64_t x) { return x * 2; }
EOF
MID_OK="$TMP_DIR/mid_lib.ok"
wf > "$MID_OK" <<'EOF'
import "cnat"

extern "C" fn pc_mid(x : Int64) -> Int64

pub fn mid_val(x : Int64) -> Int64 {
  unsafe { pc_mid(cnat::cnat_val(x)) }
}
EOF
cp "$MID_OK" "$WS/mid/src/lib.pion"
wf > "$WS/mid/src/lib_test.pion" <<'EOF'
import "cnat"

extern "C" fn pc_mid_shim(x : Int64) -> Int64

test "mid shim" {
  if (unsafe { pc_mid_shim(21L) }) != 42L { panic("pc_mid_shim") }
  if mid_val(5L) - cnat::cnat_val(5L) != 1000L { panic("mid_val") }
}
EOF
wf > "$WS/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
cnat = { path = "../cnat" }
mid = { path = "../mid" }
EOF
wf > "$WS/app/src/lib.pion" <<'EOF'
import "cnat"
import "mid"

pub fn app_sum() -> Int64 {
  mid::mid_val(5L) + cnat::cnat_val(9L)
}
EOF
wf > "$WS/app/src/lib_test.pion" <<'EOF'
import "cnat"

test "app sum" {
  if app_sum() - cnat::cnat_val(9L) - cnat::cnat_val(5L) != 1000L { panic("app_sum") }
}
EOF

no_stage_left() {
  if [ -d "$1/obj" ] && ls "$1/obj" | grep -q 'cstub_stage'; then
    fail "$2: staging directory left in $1/obj: $(ls "$1/obj" | grep cstub_stage)"
  fi
}

n_compiles() {
  grep -c '^start$' "$TMP_DIR/cc.log" || true
}

cc_all_exited() {
  _starts=$(n_compiles)
  _ends=$(grep -c '^end$' "$TMP_DIR/cc.log" || true)
  [ "$_starts" -gt 0 ] || fail "$1: no compiler ran"
  [ "$_starts" = "$_ends" ] || fail "$1: $_starts compiler(s) started, $_ends exited when pionc returned"
}

# After an error the runner's process group is killed: no compiler it started
# may still run (a killed process may linger briefly as a zombie).
cc_none_alive() {
  [ "$(n_compiles)" -gt 0 ] || fail "$1: no compiler ran"
  for _p in $(sed -n 's/^pid //p' "$TMP_DIR/cc.log"); do
    _n=0
    while [ -n "$(ps -o stat= -p "$_p" 2>/dev/null | grep -v Z || true)" ]; do
      _n=$((_n + 1))
      [ "$_n" -lt 200 ] || fail "$1: compiler process $_p still running after pionc returned"
    done
  done
}

warn_count() {
  grep -c 'warning:.*W_MARKER' "$1" || true
}

is_json() {
  python3 -S -c 'import json, sys; json.load(open(sys.argv[1]))' "$1" 2> /dev/null || fail "$2: stdout is not JSON: $(cat "$1")"
}

cstub_manifest() {
  ( cd "$1/obj" && for f in cstub_*.o; do [ -e "$f" ] || continue; printf '%s ' "$f"; cksum < "$f"; done ) | sort
}

# Bounded FIFO rendezvous (an alarm set before the FIFO is opened, on hosts
# with or without `timeout`): a regression fails the suite instead of hanging.
fifo_read() { # <fifo> <what>
  python3 -S -c 'import signal, sys; signal.alarm(120); sys.stdout.write(open(sys.argv[1]).readline())' "$1" || fail "$2"
}
fifo_write() { # <fifo> <what>
  python3 -S -c 'import signal, sys; signal.alarm(120); open(sys.argv[1], "w").write("go\n")' "$1" || fail "$2"
}

# One cold run per mode and `--jobs`: <tag> <jobs> <args...>
cold_run() {
  _tag=$1
  _j=$2
  shift 2
  _cas="$TMP_DIR/cas_$_tag$_j"
  PION_CAS_TRACE=1 PION_CACHE_DIR="$_cas" "$PIONC" test --jobs "$_j" "$@" "$WS" \
    > "$TMP_DIR/$_tag$_j.out" 2> "$TMP_DIR/$_tag$_j.err" || fail "cold $_tag --jobs $_j failed: $(cat "$TMP_DIR/$_tag$_j.out" "$TMP_DIR/$_tag$_j.err")"
  no_stage_left "$_cas" "cold $_tag --jobs $_j"
}

# --- 1. cold --jobs 1 vs --jobs 4 ---------------------------------------------
for _mode in text json norun; do
  case "$_mode" in
    text) _args="" ;;
    json) _args="--json" ;;
    norun) _args="--no-run --json" ;;
  esac
  : > "$TMP_DIR/cc.log"
  # shellcheck disable=SC2086
  cold_run "$_mode" 1 $_args
  # shellcheck disable=SC2086
  cold_run "$_mode" 4 $_args
  cc_all_exited "cold $_mode"
  [ "$(n_compiles)" = 10 ] || fail "cold $_mode: expected 10 compiles over --jobs 1 and 4, got $(n_compiles)"
  # `--no-run` names the binaries in each run's own cache directory.
  for _j in 1 4; do
    sed "s#$TMP_DIR/cas_$_mode$_j/#CAS/#g" "$TMP_DIR/$_mode$_j.out" > "$TMP_DIR/$_mode$_j.norm"
  done
  cmp -s "$TMP_DIR/${_mode}1.norm" "$TMP_DIR/${_mode}4.norm" || fail "cold $_mode: stdout differs between --jobs 1 and --jobs 4: $(diff "$TMP_DIR/${_mode}1.norm" "$TMP_DIR/${_mode}4.norm" || true)"
  grep -q 'cstub overlap: 5 compiles on 4 threads' "$TMP_DIR/${_mode}4.err" || fail "cold $_mode --jobs 4 did not overlap the c_sources: $(grep cstub "$TMP_DIR/${_mode}4.err" || true)"
  if grep -q 'cstub overlap' "$TMP_DIR/${_mode}1.err"; then
    fail "cold $_mode --jobs 1 overlapped the c_sources"
  fi
  [ "$(cstub_manifest "$TMP_DIR/cas_${_mode}1")" = "$(cstub_manifest "$TMP_DIR/cas_${_mode}4")" ] || fail "cold $_mode: cstub CAS objects differ"
  if [ "$_mode" = text ]; then
    [ "$(warn_count "$TMP_DIR/text1.err")" = 1 ] || fail "--jobs 1 printed the warning $(warn_count "$TMP_DIR/text1.err") times"
    [ "$(warn_count "$TMP_DIR/text4.err")" = 1 ] || fail "--jobs 4 printed the warning $(warn_count "$TMP_DIR/text4.err") times"
  else
    is_json "$TMP_DIR/${_mode}4.out" "cold $_mode --jobs 4"
    if grep -q 'W_MARKER' "$TMP_DIR/${_mode}1.out" "$TMP_DIR/${_mode}1.err" "$TMP_DIR/${_mode}4.out" "$TMP_DIR/${_mode}4.err"; then
      fail "cold $_mode: compiler output printed with --json"
    fi
  fi
done
grep -q '"ok":true' "$TMP_DIR/json4.out" || fail "cold --json run not ok: $(cat "$TMP_DIR/json4.out")"
echo "[PASS] cold --jobs 1 / --jobs 4 (text, --json, --no-run --json): same stdout and cstub objects"

# --- 2. overlap proof ---------------------------------------------------------
# `heavy.c` is held open (cc_ready / cc_release) while `pionc test` stands
# after the needed packages built (PION_TEST_CSTUB_DAG_DONE_PAUSE: ready /
# release): both rendezvous meet only if the compile runs beside them.
GATE="$TMP_DIR/gate"
mkdir -p "$GATE"
mkfifo "$GATE/cc_ready.fifo" "$GATE/cc_release.fifo" "$GATE/ready.fifo" "$GATE/release.fifo" "$GATE/err_done.fifo"
CAS_G="$TMP_DIR/cas_gate"
: > "$TMP_DIR/cc.log"
CSTUB_GATE="$GATE" PION_TEST_CSTUB_DAG_DONE_PAUSE="$GATE" PION_CACHE_DIR="$CAS_G" \
  "$PIONC" test --jobs 4 "$WS" > "$TMP_DIR/g.out" 2> "$TMP_DIR/g.err" &
GPID=$!
CUR_BG_PID=$GPID
fifo_read "$GATE/cc_ready.fifo" "heavy.c never started" > /dev/null
fifo_read "$GATE/ready.fifo" "pionc test never stood after the packages with heavy.c compiling" > /dev/null
fifo_write "$GATE/cc_release.fifo" "heavy.c never took its release"
fifo_write "$GATE/release.fifo" "pionc test never took its release"
CUR_BG_PID=""
wait "$GPID" || fail "gated run failed: $(cat "$TMP_DIR/g.err")"
cmp -s "$TMP_DIR/text1.out" "$TMP_DIR/g.out" || fail "gated run stdout differs"
cc_all_exited "gated run"
no_stage_left "$CAS_G" "gated run"
echo "[PASS] overlap: heavy.c compiling while pionc test stood after the needed packages"

# --- 3. warm --jobs 4 ---------------------------------------------------------
: > "$TMP_DIR/cc.log"
PION_CAS_TRACE=1 PION_CACHE_DIR="$TMP_DIR/cas_json4" "$PIONC" test --jobs 4 --json "$WS" > "$TMP_DIR/w.out" 2> "$TMP_DIR/w.err"
cmp -s "$TMP_DIR/json4.out" "$TMP_DIR/w.out" || fail "warm --json stdout differs from cold"
[ "$(grep -c 'cstub=.* HIT key=' "$TMP_DIR/w.err")" = 5 ] || fail "expected 5 cstub hits on the warm run: $(grep cstub "$TMP_DIR/w.err" || true)"
if grep -q 'cstub overlap' "$TMP_DIR/w.err"; then
  fail "warm run started a runner"
fi
[ "$(n_compiles)" = 0 ] || fail "warm run ran $(n_compiles) compile(s)"
echo "[PASS] warm --jobs 4: 5 cstub hits, no compile"

# Error runs hold `heavy.c` open (never released), wait until `small_b.c`
# failed, and stop `pionc` before it kills the runner
# (PION_TEST_CSTUB_ABORT_PAUSE), so a compile is certainly running and the C
# error already printed into the runner's keeping when the Pion error is
# handled.
gated_err_run() { # <cas> <out> <err> <args...>
  _cas=$1
  _o=$2
  _e=$3
  shift 3
  : > "$TMP_DIR/cc.log"
  _rc=0
  CSTUB_GATE="$GATE" CSTUB_ERR_GATE="$GATE" PION_TEST_CSTUB_ABORT_PAUSE="$GATE" PION_CAS_TRACE=1 PION_CACHE_DIR="$_cas" \
    "$PIONC" test --jobs 4 "$@" "$WS" > "$_o" 2> "$_e" &
  _gp=$!
  CUR_BG_PID=$_gp
  fifo_read "$GATE/cc_ready.fifo" "heavy.c never started" > /dev/null
  _brc=$(fifo_read "$GATE/err_done.fifo" "small_b.c never finished")
  [ "$_brc" != 0 ] || fail "small_b.c compiled despite #error"
  fifo_read "$GATE/ready.fifo" "pionc test never reached the runner abort" > /dev/null
  fifo_write "$GATE/release.fifo" "pionc test never took its release"
  CUR_BG_PID=""
  wait "$_gp" || _rc=$?
  [ "$_rc" -ne 0 ] || fail "error run succeeded"
}

# --- 4. Pion type error and a #error c_source ---------------------------------
cp "$WS/cnat/csrc/small_b.c" "$TMP_DIR/small_b.c.ok"
printf '%s\n' '#error C_MARKER' 'long pc_small_b(long x) { return x; }' > "$WS/cnat/csrc/small_b.c"
wf > "$WS/mid/src/lib.pion" <<'EOF'
import "cnat"

extern "C" fn pc_mid(x : Int64) -> Int64

pub fn mid_val(x : Int64) -> Int64 {
  let s : String = unsafe { pc_mid(cnat::cnat_val(x)) }
  s.length().to_int64()
}
EOF
for _mode in text json; do
  _args=""
  [ "$_mode" = json ] && _args="--json"
  CAS_E="$TMP_DIR/cas_err_$_mode"
  # shellcheck disable=SC2086
  gated_err_run "$CAS_E" "$TMP_DIR/e_$_mode.out" "$TMP_DIR/e_$_mode.err" $_args
  cc_none_alive "Pion + C errors ($_mode)"
  grep -q 'cstub overlap' "$TMP_DIR/e_$_mode.err" || fail "error run ($_mode) did not overlap the c_sources"
  grep -q 'E_' "$TMP_DIR/e_$_mode.out" "$TMP_DIR/e_$_mode.err" || fail "Pion error not reported ($_mode): $(cat "$TMP_DIR/e_$_mode.out" "$TMP_DIR/e_$_mode.err")"
  if grep -q 'C_MARKER\|W_MARKER\|failed to compile c_source' "$TMP_DIR/e_$_mode.out" "$TMP_DIR/e_$_mode.err"; then
    fail "C output leaked beside the Pion error ($_mode): $(grep 'C_MARKER\|W_MARKER\|c_source' "$TMP_DIR/e_$_mode.out" "$TMP_DIR/e_$_mode.err")"
  fi
  [ "$_mode" = text ] || is_json "$TMP_DIR/e_$_mode.out" "Pion + C errors --json"
  no_stage_left "$CAS_E" "Pion + C errors ($_mode)"
  # The same Pion error, alone, with --jobs 1.
  _rc=0
  # shellcheck disable=SC2086
  PION_CACHE_DIR="$TMP_DIR/cas_err1_$_mode" "$PIONC" test --jobs 1 $_args "$WS" > "$TMP_DIR/e1_$_mode.out" 2> "$TMP_DIR/e1_$_mode.err" || _rc=$?
  [ "$_rc" -ne 0 ] || fail "--jobs 1 error run succeeded"
  cmp -s "$TMP_DIR/e1_$_mode.out" "$TMP_DIR/e_$_mode.out" || fail "Pion error stdout differs between --jobs 1 and 4 ($_mode)"
  grep -v '^\[cas' "$TMP_DIR/e_$_mode.err" > "$TMP_DIR/e_$_mode.err.notrace" || true
  cmp -s "$TMP_DIR/e1_$_mode.err" "$TMP_DIR/e_$_mode.err.notrace" || fail "Pion error stderr differs between --jobs 1 and 4 ($_mode): $(diff "$TMP_DIR/e1_$_mode.err" "$TMP_DIR/e_$_mode.err.notrace" || true)"
done
echo "[PASS] Pion type error + #error c_source (text, --json): only the Pion error, as with --jobs 1"

# --- 5. a broken c_source alone -----------------------------------------------
cp "$MID_OK" "$WS/mid/src/lib.pion"
: > "$TMP_DIR/cc.log"
for _mode in text json; do
  _args=""
  [ "$_mode" = json ] && _args="--json"
  for J in 1 4; do
    CAS_C="$TMP_DIR/cas_c_$_mode$J"
    _rc=0
    # shellcheck disable=SC2086
    PION_CACHE_DIR="$CAS_C" "$PIONC" test --jobs "$J" $_args "$WS" > "$TMP_DIR/c_$_mode$J.out" 2> "$TMP_DIR/c_$_mode$J.err" || _rc=$?
    [ "$_rc" -ne 0 ] || fail "broken c_source run succeeded with --jobs $J ($_mode)"
    grep -q 'failed to compile c_source [^ ]*small_b.c' "$TMP_DIR/c_$_mode$J.out" "$TMP_DIR/c_$_mode$J.err" || fail "--jobs $J ($_mode): no c_source error: $(cat "$TMP_DIR/c_$_mode$J.out" "$TMP_DIR/c_$_mode$J.err")"
    grep -q 'C_MARKER' "$TMP_DIR/c_$_mode$J.out" "$TMP_DIR/c_$_mode$J.err" || fail "--jobs $J ($_mode): the compiler's error was not shown"
    no_stage_left "$CAS_C" "broken c_source --jobs $J ($_mode)"
  done
  cmp -s "$TMP_DIR/c_${_mode}1.out" "$TMP_DIR/c_${_mode}4.out" || fail "C error stdout differs ($_mode): $(diff "$TMP_DIR/c_${_mode}1.out" "$TMP_DIR/c_${_mode}4.out" || true)"
  cmp -s "$TMP_DIR/c_${_mode}1.err" "$TMP_DIR/c_${_mode}4.err" || fail "C error stderr differs ($_mode): $(diff "$TMP_DIR/c_${_mode}1.err" "$TMP_DIR/c_${_mode}4.err" || true)"
  if [ "$_mode" = json ]; then
    is_json "$TMP_DIR/c_json4.out" "broken c_source --json"
    [ ! -s "$TMP_DIR/c_json4.err" ] || fail "broken c_source --json wrote to stderr: $(cat "$TMP_DIR/c_json4.err")"
  fi
done
cc_all_exited "broken c_source"
cp "$TMP_DIR/small_b.c.ok" "$WS/cnat/csrc/small_b.c"
echo "[PASS] broken c_source: the same error with --jobs 1 and --jobs 4 (text, --json)"

# --- 6. runner without a result -----------------------------------------------
CAS_F="$TMP_DIR/cas_fallback"
: > "$TMP_DIR/cc.log"
PION_TEST_CSTUB_RUNNER_NO_RESULT=1 PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS_F" \
  "$PIONC" test --jobs 4 "$WS" > "$TMP_DIR/f.out" 2> "$TMP_DIR/f.err" || fail "fallback run failed: $(cat "$TMP_DIR/f.err")"
grep -q 'cstub overlap: no complete result, compiling in-process' "$TMP_DIR/f.err" || fail "fallback not taken"
cmp -s "$TMP_DIR/text1.out" "$TMP_DIR/f.out" || fail "fallback stdout differs"
[ "$(warn_count "$TMP_DIR/f.err")" = 1 ] || fail "fallback printed the warning $(warn_count "$TMP_DIR/f.err") times"
[ "$(cstub_manifest "$TMP_DIR/cas_text1")" = "$(cstub_manifest "$CAS_F")" ] || fail "fallback cstub CAS objects differ"
cc_all_exited "fallback"
no_stage_left "$CAS_F" "fallback"
[ "$(sed -n 's/^out heavy //p' "$TMP_DIR/cc.log" | wc -l | tr -d ' ')" = 2 ] || fail "expected heavy.c compiled twice (runner, then in-process)"
[ "$(sed -n 's/^out heavy //p' "$TMP_DIR/cc.log" | sort -u | wc -l | tr -d ' ')" = 2 ] || fail "the in-process fallback reused the runner's staging directory: $(sed -n 's/^out heavy //p' "$TMP_DIR/cc.log")"
echo "[PASS] runner without a result: recompiled in-process in a fresh stage, same results, warning once"

# --- 7. --json: a missing C compiler, an oversized compiler output -----------
json_parity() { # <tag> <what>
  for J in 1 4; do
    _rc=0
    PION_CACHE_DIR="$TMP_DIR/cas_$1$J" "$PIONC" test --jobs "$J" --json "$WS" > "$TMP_DIR/$1$J.out" 2> "$TMP_DIR/$1$J.err" || _rc=$?
    [ "$_rc" -ne 0 ] || fail "$2: --jobs $J succeeded"
    [ ! -s "$TMP_DIR/$1$J.err" ] || fail "$2: --jobs $J wrote to stderr: $(cat "$TMP_DIR/$1$J.err")"
    is_json "$TMP_DIR/$1$J.out" "$2 --jobs $J"
    grep -q 'failed to compile c_source' "$TMP_DIR/$1$J.out" || fail "$2: --jobs $J: no c_source error: $(cat "$TMP_DIR/$1$J.out")"
    no_stage_left "$TMP_DIR/cas_$1$J" "$2 --jobs $J"
  done
  cmp -s "$TMP_DIR/${1}1.out" "$TMP_DIR/${1}4.out" || fail "$2: JSON differs between --jobs 1 and --jobs 4: $(diff "$TMP_DIR/${1}1.out" "$TMP_DIR/${1}4.out" || true)"
  # The same failure, traced: it went through the runner.
  _rc=0
  PION_CAS_TRACE=1 PION_CACHE_DIR="$TMP_DIR/cas_${1}t" "$PIONC" test --jobs 4 --json "$WS" > "$TMP_DIR/${1}t.out" 2> "$TMP_DIR/${1}t.err" || _rc=$?
  [ "$_rc" -ne 0 ] || fail "$2: traced --jobs 4 succeeded"
  grep -q 'cstub overlap: 5 compiles on 4 threads' "$TMP_DIR/${1}t.err" || fail "$2: --jobs 4 did not overlap the c_sources: $(grep cstub "$TMP_DIR/${1}t.err" || true)"
  cmp -s "$TMP_DIR/${1}1.out" "$TMP_DIR/${1}t.out" || fail "$2: traced --jobs 4 JSON differs"
}
( CC=/nonexistent/pion_no_cc; export CC; json_parity nocc "missing C compiler" ) || exit 1
python3 -S - "$WS/cnat/csrc/small_b.c" <<'PY'
import sys
with open(sys.argv[1], "w") as f:
    for i in range(300):
        f.write(f"#warning LONG_OUTPUT_{i:04d}_padding_padding_padding_padding\n")
    f.write("#error C_LONG_MARKER\n")
PY
json_parity long "oversized compiler output"
grep -q 'output truncated' "$TMP_DIR/long1.out" || fail "oversized compiler output: the excerpt was not truncated: $(head -c 400 "$TMP_DIR/long1.out")"
cp "$TMP_DIR/small_b.c.ok" "$WS/cnat/csrc/small_b.c"
echo "[PASS] --json: a missing C compiler and an oversized output give the same JSON with --jobs 1 and --jobs 4"

echo "test_parallel_c_sources: all OK"
