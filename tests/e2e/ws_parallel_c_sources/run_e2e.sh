#!/bin/sh
# Workspace `c_sources` compiled beside the package DAG (`pionc build --jobs N`,
# N > 1): the misses run in a `pionc --internal-cstub-runner` child (its own
# process group) started before the DAG, their output kept per compile, and
# are published after the DAG in topological order.
#   1. Cold `--jobs 1` (in-process, after the DAG) vs cold `--jobs 4`
#      (overlapped): byte-identical binaries and `cstub_*` CAS objects, the
#      compiler warning printed once either way.
#   2. Overlap proof (FIFO rendezvous, no timing): a compile is held open
#      while `pionc` stands after the DAG.
#   3. Warm `--jobs 4` rebuild: every `c_source` a CAS hit, no compile.
#   4. A Pion type error with `c_sources` still compiling: the Pion error is
#      reported, every compiler started has exited, no staging directory left.
#   5. A Pion type error and a `#error` c_source: the Pion error wins and not
#      a byte of the C error reaches stdout or stderr.
#   6. A broken `c_source` alone: the same C error with `--jobs 1` and `--jobs 4`.
#   7. A runner that leaves no result: the misses are compiled again in-process
#      (same binary), its kept output dropped (the warning printed once).
set -eu
. "$(dirname -- "$0")/../lib.sh"

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  */*) PIONC="$(CDPATH= cd -- "$(dirname -- "$PIONC")" && pwd)/$(basename -- "$PIONC")" ;;
esac

TMP_DIR=$(mktemp -d)
# On any exit: kill the one background build not yet waited for (its exact
# pid; its runner then kills its own process group through the parent-death
# pipe), then remove the scratch directory. Pids already waited for are never
# signalled.
CUR_BG_PID=""
cleanup() {
  if [ -n "$CUR_BG_PID" ]; then
    kill -9 "$CUR_BG_PID" 2>/dev/null || true
  fi
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

fail() {
  echo "FAIL (ws_parallel_c_sources): $*" >&2
  exit 1
}

echo "=== E2E: workspace c_sources overlapped with the package DAG ==="

# `cc` wrapper: one line per start and per exit of a real compile (`-c`; the
# `--version` probes are not counted) and the pids of the wrapper and the
# compiler, so the suite can check that no compiler outlives `pionc`. With
# CSTUB_GATE set, the compile of `heavy.c` reports on
# `$CSTUB_GATE/cc_ready.fifo` and waits on `cc_release.fifo`; with
# CSTUB_ERR_GATE set, the compile of `small_b.c` reports its exit code on
# `$CSTUB_ERR_GATE/err_done.fifo` once the compiler has returned. Each compile
# logs the directory of its `-o` output (`out <file> <dir>`).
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
wf > "$WS/mid/pion.toml" <<'EOF'
[package]
name = "mid"
version = "0.1.0"

[dependencies]
cnat = { path = "../cnat" }

[link]
c_sources = ["csrc/mid.c"]
EOF
wf > "$WS/mid/csrc/mid.c" <<'EOF'
#include <stdint.h>
int64_t pc_mid(int64_t x) { return x + 1000; }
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
wf > "$WS/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
cnat = { path = "../cnat" }
mid = { path = "../mid" }
EOF
wf > "$WS/app/src/main.pion" <<'EOF'
import "cnat"
import "mid"

fn main(world : World) -> Unit {
  io_println(world, "sum=" + (mid::mid_val(5L) + cnat::cnat_val(9L)).to_string())
}
EOF

no_stage_left() {
  if [ -d "$1/obj" ] && ls "$1/obj" | grep -q 'cstub_stage'; then
    fail "$2: staging directory left in $1/obj: $(ls "$1/obj" | grep cstub_stage)"
  fi
}

cc_all_exited() {
  _starts=$(grep -c '^start$' "$TMP_DIR/cc.log" || true)
  _ends=$(grep -c '^end$' "$TMP_DIR/cc.log" || true)
  [ "$_starts" -gt 0 ] || fail "$1: no compiler ran"
  [ "$_starts" = "$_ends" ] || fail "$1: $_starts compiler(s) started, $_ends exited when pionc returned"
}

# After a build error the runner's process group is killed: no compiler it
# started may still run (a killed process may linger briefly as a zombie).
cc_none_alive() {
  [ "$(grep -c '^start$' "$TMP_DIR/cc.log" || true)" -gt 0 ] || fail "$1: no compiler ran"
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

cstub_manifest() {
  ( cd "$1/obj" && for f in cstub_*.o; do printf '%s ' "$f"; cksum < "$f"; done ) | sort
}

# Bounded FIFO rendezvous: a regression fails the suite instead of hanging it.
# (macOS has no `timeout`: there the CI job's own time limit bounds it.)
TIMEOUT=""
if command -v timeout > /dev/null 2>&1; then
  TIMEOUT="timeout 120"
fi
fifo_read() { # <fifo> <what>
  $TIMEOUT sh -c 'read _l < "$1" && printf "%s\n" "$_l"' sh "$1" || fail "$2"
}
fifo_write() { # <fifo> <what>
  $TIMEOUT sh -c 'echo go > "$1"' sh "$1" || fail "$2"
}

# --- 1. cold --jobs 1 vs cold --jobs 4 ----------------------------------------
# Every output is named `app` (in its own directory): a Mach-O linker's ad-hoc
# signature names the output file, so differently named binaries differ.
for _d in bin1 bin4 bin_g bin1w bin4w bin_err bin_c1 bin_c4 bin_f bin_k; do
  mkdir -p "$TMP_DIR/$_d"
done
CAS1="$TMP_DIR/cas1"
CAS4="$TMP_DIR/cas4"
: > "$TMP_DIR/cc.log"
PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS1" "$PIONC" build --jobs 1 -o "$TMP_DIR/bin1/app" "$WS/app" 2> "$TMP_DIR/j1.trace"
PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS4" "$PIONC" build --jobs 4 -o "$TMP_DIR/bin4/app" "$WS/app" 2> "$TMP_DIR/j4.trace"
cc_all_exited "cold builds"
[ "$(grep -c '^start$' "$TMP_DIR/cc.log")" = 8 ] || fail "expected 8 compiles over the two cold builds, got $(grep -c '^start$' "$TMP_DIR/cc.log")"
OUT1=$("$TMP_DIR/bin1/app")
OUT4=$("$TMP_DIR/bin4/app")
[ "$OUT1" = "$OUT4" ] || fail "outputs differ: $OUT1 vs $OUT4"
case "$OUT1" in sum=*) ;; *) fail "unexpected output: $OUT1" ;; esac
cmp -s "$TMP_DIR/bin1/app" "$TMP_DIR/bin4/app" || fail "--jobs 1 and --jobs 4 binaries differ"
grep -q 'cstub overlap: 4 compiles on 4 threads' "$TMP_DIR/j4.trace" || fail "--jobs 4 did not overlap the c_sources: $(grep 'cstub' "$TMP_DIR/j4.trace")"
if grep -q 'cstub overlap' "$TMP_DIR/j1.trace"; then
  fail "--jobs 1 overlapped the c_sources"
fi
[ "$(grep -c 'cstub=.* MISS key=' "$TMP_DIR/j4.trace")" = 4 ] || fail "expected 4 cstub misses with --jobs 4"
[ "$(warn_count "$TMP_DIR/j1.trace")" = 1 ] || fail "--jobs 1 printed the warning $(warn_count "$TMP_DIR/j1.trace") times"
[ "$(warn_count "$TMP_DIR/j4.trace")" = 1 ] || fail "--jobs 4 printed the warning $(warn_count "$TMP_DIR/j4.trace") times"
[ "$(cstub_manifest "$CAS1")" = "$(cstub_manifest "$CAS4")" ] || fail "cstub CAS objects differ between --jobs 1 and --jobs 4"
no_stage_left "$CAS1" "cold --jobs 1"
no_stage_left "$CAS4" "cold --jobs 4"
echo "[PASS] cold --jobs 1 / --jobs 4: identical binary and cstub objects, warning printed once"

# --- 2. overlap proof ---------------------------------------------------------
# `heavy.c` is held open (cc_ready / cc_release) while `pionc` stands after the
# DAG (PION_TEST_CSTUB_DAG_DONE_PAUSE: ready / release): both rendezvous meet
# only if the compile runs beside the DAG. `timeout` bounds a regression.
GATE="$TMP_DIR/gate"
mkdir -p "$GATE"
mkfifo "$GATE/cc_ready.fifo" "$GATE/cc_release.fifo" "$GATE/ready.fifo" "$GATE/release.fifo" "$GATE/err_done.fifo"
CAS_G="$TMP_DIR/cas_gate"
: > "$TMP_DIR/cc.log"
CSTUB_GATE="$GATE" PION_TEST_CSTUB_DAG_DONE_PAUSE="$GATE" PION_CACHE_DIR="$CAS_G" \
  "$PIONC" build --jobs 4 -o "$TMP_DIR/bin_g/app" "$WS/app" 2> "$TMP_DIR/g.err" &
GPID=$!
CUR_BG_PID=$GPID
fifo_read "$GATE/cc_ready.fifo" "heavy.c never started" > /dev/null
fifo_read "$GATE/ready.fifo" "pionc never reached the end of the DAG with heavy.c compiling" > /dev/null
fifo_write "$GATE/cc_release.fifo" "heavy.c never took its release"
fifo_write "$GATE/release.fifo" "pionc never took its release"
CUR_BG_PID=""
wait "$GPID" || fail "gated build failed: $(cat "$TMP_DIR/g.err")"
cmp -s "$TMP_DIR/bin1/app" "$TMP_DIR/bin_g/app" || fail "gated build binary differs"
cc_all_exited "gated build"
echo "[PASS] overlap: heavy.c compiling while pionc stood after the package DAG"

# --- 3. warm --jobs 4 ---------------------------------------------------------
: > "$TMP_DIR/cc.log"
PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS4" "$PIONC" build --jobs 4 -o "$TMP_DIR/bin4w/app" "$WS/app" 2> "$TMP_DIR/j4w.trace"
# Compared with a warm `--jobs 1` rebuild, not with the cold binary: on macOS a
# warm relink of a workspace with `c_sources` differs from its cold link with
# any `--jobs` (the same before overlapping them).
PION_CACHE_DIR="$CAS1" "$PIONC" build --jobs 1 -o "$TMP_DIR/bin1w/app" "$WS/app" 2> /dev/null
cmp -s "$TMP_DIR/bin1w/app" "$TMP_DIR/bin4w/app" || fail "warm --jobs 4 binary differs from warm --jobs 1"
[ "$(grep -c 'cstub=.* HIT key=' "$TMP_DIR/j4w.trace")" = 4 ] || fail "expected 4 cstub hits on the warm build"
if grep -q 'cstub=.* MISS key=\|cstub overlap' "$TMP_DIR/j4w.trace"; then
  fail "warm build recompiled a c_source"
fi
[ "$(grep -c '^start$' "$TMP_DIR/cc.log")" = 0 ] || fail "warm build ran $(grep -c '^start$' "$TMP_DIR/cc.log") compile(s)"
echo "[PASS] warm --jobs 4: 4 cstub hits, no compile, same binary"

# Error builds hold `heavy.c` open (cc_ready / cc_release, never released)
# and stop `pionc` before it kills the runner (PION_TEST_CSTUB_ABORT_PAUSE),
# so a compile is certainly running when the Pion error is handled.
# With a 4th argument, `small_b.c` must have failed before the abort goes on.
gated_err_build() { # <cas> <out> <err> [wait-for-small_b]
  : > "$TMP_DIR/cc.log"
  _rc=0
  _eg=""
  [ $# -ge 4 ] && _eg="$GATE"
  CSTUB_GATE="$GATE" CSTUB_ERR_GATE="$_eg" PION_TEST_CSTUB_ABORT_PAUSE="$GATE" PION_CAS_TRACE=1 PION_CACHE_DIR="$1" \
    "$PIONC" build --jobs 4 -o "$TMP_DIR/bin_err/app" "$WS/app" > "$2" 2> "$3" &
  _gp=$!
  CUR_BG_PID=$_gp
  fifo_read "$GATE/cc_ready.fifo" "heavy.c never started" > /dev/null
  if [ -n "$_eg" ]; then
    _brc=$(fifo_read "$GATE/err_done.fifo" "small_b.c never finished")
    [ "$_brc" != 0 ] || fail "small_b.c compiled despite #error"
  fi
  fifo_read "$GATE/ready.fifo" "pionc never reached the runner abort" > /dev/null
  fifo_write "$GATE/release.fifo" "pionc never took its release"
  CUR_BG_PID=""
  wait "$_gp" || _rc=$?
  [ "$_rc" -ne 0 ] || fail "error build succeeded"
}

# --- 4. Pion type error while c_sources compile -------------------------------
wf > "$WS/mid/src/lib.pion" <<'EOF'
import "cnat"

extern "C" fn pc_mid(x : Int64) -> Int64

pub fn mid_val(x : Int64) -> Int64 {
  let s : String = unsafe { pc_mid(cnat::cnat_val(x)) }
  s.length().to_int64()
}
EOF
CAS_E="$TMP_DIR/cas_err"
gated_err_build "$CAS_E" "$TMP_DIR/e.out" "$TMP_DIR/e.err"
cc_none_alive "Pion type error"
grep -q 'cstub overlap' "$TMP_DIR/e.err" || fail "type error build did not overlap the c_sources"
grep -q '"code":"E_' "$TMP_DIR/e.out" "$TMP_DIR/e.err" || fail "no Pion diagnostic: $(cat "$TMP_DIR/e.out" "$TMP_DIR/e.err")"
if grep -q 'failed to compile c_source\|W_MARKER' "$TMP_DIR/e.out" "$TMP_DIR/e.err"; then
  fail "C compiler output reported beside the Pion error"
fi
[ ! -e "$TMP_DIR/bin_err/app" ] || fail "type error build wrote a binary"
no_stage_left "$CAS_E" "Pion type error"
echo "[PASS] Pion type error: reported alone, the running compiles killed, no staging left"

# --- 5. Pion type error and a #error c_source ---------------------------------
cp "$WS/cnat/csrc/small_b.c" "$TMP_DIR/small_b.c.ok"
printf '%s\n' '#error C_MARKER' 'long pc_small_b(long x) { return x; }' > "$WS/cnat/csrc/small_b.c"
CAS_E2="$TMP_DIR/cas_err2"
gated_err_build "$CAS_E2" "$TMP_DIR/e2.out" "$TMP_DIR/e2.err" small_b
cc_none_alive "Pion + C errors"
grep -q '"code":"E_' "$TMP_DIR/e2.out" "$TMP_DIR/e2.err" || fail "Pion error not reported: $(cat "$TMP_DIR/e2.out")"
if grep -q 'C_MARKER\|failed to compile c_source' "$TMP_DIR/e2.out" "$TMP_DIR/e2.err"; then
  fail "C error leaked beside the Pion error: $(grep 'C_MARKER\|c_source' "$TMP_DIR/e2.out" "$TMP_DIR/e2.err")"
fi
no_stage_left "$CAS_E2" "Pion + C errors"
echo "[PASS] Pion type error + #error c_source (failed before the abort): only the Pion error, no C output"

# --- 6. a broken c_source alone -----------------------------------------------
cp "$MID_OK" "$WS/mid/src/lib.pion"
: > "$TMP_DIR/cc.log"
for J in 1 4; do
  CAS_C="$TMP_DIR/cas_c$J"
  RC=0
  PION_CACHE_DIR="$CAS_C" "$PIONC" build --jobs "$J" -o "$TMP_DIR/bin_c$J/app" "$WS/app" > "$TMP_DIR/c$J.out" 2> "$TMP_DIR/c$J.err" || RC=$?
  [ "$RC" -ne 0 ] || fail "broken c_source build succeeded with --jobs $J"
  grep -o 'failed to compile c_source [^ ]*small_b.c with [^ ]* (exit code [0-9]*)' "$TMP_DIR/c$J.out" "$TMP_DIR/c$J.err" | sed 's/^[^:]*://' > "$TMP_DIR/c$J.msg" || true
  [ -s "$TMP_DIR/c$J.msg" ] || fail "--jobs $J: no c_source error: $(cat "$TMP_DIR/c$J.out" "$TMP_DIR/c$J.err")"
  [ "$(grep -c 'C_MARKER' "$TMP_DIR/c$J.err" || true)" -ge 1 ] || fail "--jobs $J: the compiler's error was not shown"
  no_stage_left "$CAS_C" "broken c_source --jobs $J"
done
cmp -s "$TMP_DIR/c1.msg" "$TMP_DIR/c4.msg" || fail "C error differs: $(cat "$TMP_DIR/c1.msg") vs $(cat "$TMP_DIR/c4.msg")"
cc_all_exited "broken c_source"
cp "$TMP_DIR/small_b.c.ok" "$WS/cnat/csrc/small_b.c"
echo "[PASS] broken c_source: same error with --jobs 1 and --jobs 4, no staging left"

# --- 7. runner without a result -----------------------------------------------
CAS_F="$TMP_DIR/cas_fallback"
: > "$TMP_DIR/cc.log"
PION_TEST_CSTUB_RUNNER_NO_RESULT=1 PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS_F" \
  "$PIONC" build --jobs 4 -o "$TMP_DIR/bin_f/app" "$WS/app" 2> "$TMP_DIR/f.trace" || fail "fallback build failed: $(cat "$TMP_DIR/f.trace")"
grep -q 'cstub overlap: no complete result, compiling in-process' "$TMP_DIR/f.trace" || fail "fallback not taken"
cmp -s "$TMP_DIR/bin1/app" "$TMP_DIR/bin_f/app" || fail "fallback binary differs"
[ "$(warn_count "$TMP_DIR/f.trace")" = 1 ] || fail "fallback printed the warning $(warn_count "$TMP_DIR/f.trace") times"
[ "$(cstub_manifest "$CAS1")" = "$(cstub_manifest "$CAS_F")" ] || fail "fallback cstub CAS objects differ"
cc_all_exited "fallback"
no_stage_left "$CAS_F" "fallback"
[ "$(sed -n 's/^out heavy //p' "$TMP_DIR/cc.log" | wc -l | tr -d ' ')" = 2 ] || fail "expected heavy.c compiled twice (runner, then in-process)"
[ "$(sed -n 's/^out heavy //p' "$TMP_DIR/cc.log" | sort -u | wc -l | tr -d ' ')" = 2 ] || fail "the in-process fallback reused the runner's staging directory: $(sed -n 's/^out heavy //p' "$TMP_DIR/cc.log")"
echo "[PASS] runner without a result: recompiled in-process in a fresh stage, same binary, warning once"

# --- 8. the parent killed outright --------------------------------------------
# `pionc` is SIGKILLed while the `heavy.c` wrapper is held at its gate (its
# compiler not started yet; the other compiles may be running or done): the
# runner reads EOF on its parent-death pipe, kills its process group (the
# wrapper among it) and exits; the suite then polls until none of the logged
# processes runs.
CAS_K="$TMP_DIR/cas_kill"
: > "$TMP_DIR/cc.log"
CSTUB_GATE="$GATE" PION_CACHE_DIR="$CAS_K" "$PIONC" build --jobs 4 -o "$TMP_DIR/bin_k/app" "$WS/app" > /dev/null 2>&1 &
KPID=$!
CUR_BG_PID=$KPID
fifo_read "$GATE/cc_ready.fifo" "heavy.c never started" > /dev/null
kill -9 "$KPID"
CUR_BG_PID=""
wait "$KPID" 2>/dev/null || true
cc_none_alive "parent killed"
echo "[PASS] parent killed outright: the runner took every compiler down with it"

echo "ws_parallel_c_sources: all OK"
