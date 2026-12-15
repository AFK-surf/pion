#!/bin/sh
# Windows gate (bootstrap, or e2e on a prebuilt out/). The CI job has a hard
# 3-minute cap and a shared 4-CPU runner, so every addition shows its cost:
#
# - A background step (independent work in its own temp dir, ephemeral ports):
#     bg_task <id> "<label>" <cmd...>        # log: $TMP_DIR/<id>.log
#   (bg_task_low for CPU-heavy steps off the critical path). It is joined by
#   bg_task_join_all before the gate ends (or earlier by bg_task_join <id>);
#   cleanup, the failure dump and the CI watchdog pick it up from the registry.
#   Use the gate CAS ($PION_CACHE_DIR) unless the step asserts CAS hits/misses,
#   then give it `env PION_CACHE_DIR="$TMP_DIR/cas_<id>"`.
# - A foreground step: run it in place and end it with `seg_mark "<label>"`.
#
# The log then has `[SEG] <label>: +<t>s (<dt>s)` for foreground sections and
# `[BG_TIME] <label>: start/end/dur/joined` (+ `[BG_CPU]`) for background steps.
set -eu

ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
OUT_DIR="$ROOT_DIR/out"
RT_DIR="$ROOT_DIR/runtime"
# Windows x86_64 (amd64_win, MSYS2 UCRT64 GCC) or Windows ARM64 (arm64_win,
# MSYS2 CLANGARM64 Clang), as the toolchain in use targets (scripts/win-arch.sh).
. "$ROOT_DIR/scripts/win-arch.sh"
WIN_QBE_T="amd64_win"
WIN_ARCH="x86_64"
WIN_AS_FLAGS="-Wa,-mbig-obj"
case "$(pion_win_arch "${CC:-}")" in
  aarch64)
    WIN_QBE_T="arm64_win"
    WIN_ARCH="ARM64"
    # LLVM's COFF writer switches to big-obj by itself
    WIN_AS_FLAGS=""
    ;;
esac
if [ "$WIN_QBE_T" = arm64_win ]; then
  CC="${CC:-clang}"
else
  CC="${CC:-gcc}"
fi

mkdir -p "$OUT_DIR"

MODE="full"
while [ $# -gt 0 ]; do
  case "$1" in
    --bootstrap-only) MODE="bootstrap"; shift ;;
    --e2e-only) MODE="e2e"; shift ;;
    *) echo "usage: test-windows.sh [--bootstrap-only | --e2e-only]" >&2; exit 2 ;;
  esac
done

now_ms() {
  python3 -c 'import time; print(int(time.time()*1000))'
}
T_GATE_START="$(now_ms)"

# Assemble and link a Windows x86_64 `.s` file (arm64_win uses direct `qbe --obj` COFF).
win_asm_link() {
  _in="$1"
  _out="$2"
  _rt="$3"
  # shellcheck disable=SC2086
  "$CC" $WIN_AS_FLAGS -c "$_in" -o "${_in%.s}.o"
  "$CC" "${_in%.s}.o" "$_rt" -lm -lws2_32 -Wl,--stack,16777216 -o "$_out"
}

TMP_DIR="$(mktemp -d)"
. "$ROOT_DIR/scripts/bg-lib.sh"
. "$ROOT_DIR/scripts/bg-tasks.sh"
# The std package lists of [5/5] (scripts/std-pkgs.sh), worked out once here,
# before any background step loads the CPUs: under that load the script's
# MSYS2 process starts cost about 13 s of the critical path (two calls).
if [ "$MODE" != "bootstrap" ]; then
  STD_E2E_REST=$(sh "$ROOT_DIR/scripts/std-pkgs.sh" e2e-windows-rest)
  STD_UNIT=$(sh "$ROOT_DIR/scripts/std-pkgs.sh" unit-windows)
  seg_mark "std package lists"
fi
DEADLINE_PID=""
cleanup() {
  _ec=$?
  if [ -n "${CPU_SAMPLER_PID:-}" ]; then
    kill "$CPU_SAMPLER_PID" 2>/dev/null || true
    CPU_SAMPLER_PID=""
  fi
  if [ -n "$DEADLINE_PID" ]; then
    kill "$DEADLINE_PID" 2>/dev/null || true
    wait "$DEADLINE_PID" 2>/dev/null || true
    DEADLINE_PID=""
  fi
  if [ "$_ec" -ne 0 ]; then
    dump_active_bg_logs
  fi
  # shellcheck disable=SC2046
  bg_kill $(bg_task_pids)
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Verify Windows Job Object cleanup and fail-closed startup gates:
# 1. A failing wrapper that leaves a detached native child must propagate
#    failure through bg_finish AND leave the child dead.
# 2. EOF on child_code's release pipe must exit non-zero without starting the workload.
# 3. AssignProcessToJobObject failure in a normal-env bg_start must fail closed,
#    preserve the Win32 error, and never start the workload.
verify_bg_win_job() {
  _job_pid_file="$TMP_DIR/job_probe_child.pid"
  _job_log="$TMP_DIR/job_probe.log"
  rm -f "$_job_pid_file"
  _job_rc=0
  (
    bg_start "$_job_log" python3 -c '
import os, subprocess, sys
child = subprocess.Popen(
    [sys.executable, "-c", "import os, sys, time; print(os.getpid(), flush=True); time.sleep(30)"],
    stdin=subprocess.DEVNULL,
    stdout=subprocess.PIPE,
    stderr=subprocess.DEVNULL,
)
pid_line = child.stdout.readline().decode("ascii").strip()
with open(sys.argv[1], "w") as f:
    f.write(pid_line)
os._exit(1)
' "$_job_pid_file"
    bg_finish "bg-lib job probe" "$BG_PID" "$_job_log"
  ) >/dev/null 2>&1 || _job_rc=$?
  if [ "$_job_rc" -eq 0 ]; then
    echo "FAIL: bg_finish unexpectedly succeeded for failing job probe" >&2
    cat "$_job_log" >&2 || true
    exit 1
  fi
  if [ ! -s "$_job_pid_file" ]; then
    echo "FAIL: bg-lib job probe did not write native child PID" >&2
    cat "$_job_log" >&2 || true
    exit 1
  fi
  python3 - "$_job_pid_file" "$ROOT_DIR/scripts/bg-lib.sh" <<'PYEOF'
import ast, ctypes, ctypes.wintypes as w, re, subprocess, sys

# 1. Reparented native child must be dead after bg_finish.
pid = int(open(sys.argv[1]).read().strip())
k32 = ctypes.WinDLL("kernel32", use_last_error=True)
k32.OpenProcess.argtypes = [w.DWORD, w.BOOL, w.DWORD]
k32.OpenProcess.restype = w.HANDLE
k32.WaitForSingleObject.argtypes = [w.HANDLE, w.DWORD]
k32.WaitForSingleObject.restype = w.DWORD
k32.CloseHandle.argtypes = [w.HANDLE]
k32.CloseHandle.restype = w.BOOL
h = k32.OpenProcess(0x00100000, False, pid)
if h:
    res = k32.WaitForSingleObject(h, 0)
    k32.CloseHandle(h)
    assert res == 0, f"FAIL: native child PID {pid} still alive after bg_finish (wait={res})"

# 2. EOF on child_code release pipe must NOT start the workload.
txt = open(sys.argv[2]).read()
m = re.search(r"_bg_py='\n(.*?)\n'\n", txt, re.S)
assert m, "missing _bg_py"
tree = ast.parse(m.group(1))
child_src = None
for node in ast.walk(tree):
    if isinstance(node, ast.Assign) and len(node.targets) == 1 and getattr(node.targets[0], "id", "") == "child_code":
        child_src = ast.literal_eval(node.value)
        break
assert child_src, "missing child_code"
r_eof = subprocess.run(
    [sys.executable, "-c", child_src, "sh", "-c", "echo WORKLOAD_STARTED"],
    input=b"",
    capture_output=True,
)
assert r_eof.returncode != 0, f"FAIL: child_code succeeded on EOF (rc={r_eof.returncode})"
assert b"WORKLOAD_STARTED" not in r_eof.stdout, f"FAIL: workload started on EOF: {r_eof.stdout!r}"
print(f"[PASS] bg-lib Windows Job Object reparented-child cleanup & EOF fail-closed verified (child pid={pid} exited, eof_rc={r_eof.returncode})")
PYEOF

  # 3. Normal-env AssignProcessToJobObject failure must fail closed with Win32 error and never run workload.
  _inj_dir="$TMP_DIR/win_job_inject"
  _inj_marker="$TMP_DIR/win_job_inject.marker"
  _inj_log="$TMP_DIR/win_job_inject.log"
  mkdir -p "$_inj_dir"
  rm -f "$_inj_marker" "$_inj_log"
  cat > "$_inj_dir/sitecustomize.py" <<'PYEOF'
import ctypes
_orig_windll = ctypes.WinDLL
class _FailAssign:
    def __init__(self, inner):
        self._inner = inner
    def __getattr__(self, name):
        if name == "AssignProcessToJobObject":
            class _Fn:
                argtypes = None
                restype = None
                def __call__(self, _job, _proc):
                    ctypes.set_last_error(5)
                    return 0
            return _Fn()
        return getattr(self._inner, name)
def _patched_windll(name, *args, **kwargs):
    dll = _orig_windll(name, *args, **kwargs)
    if str(name).lower().startswith("kernel32"):
        return _FailAssign(dll)
    return dll
ctypes.WinDLL = _patched_windll
PYEOF
  _inj_rc=0
  (
    export PYTHONPATH="$(cygpath -w "$_inj_dir")${PYTHONPATH:+;$PYTHONPATH}"
    bg_start "$_inj_log" sh -c 'echo WORKLOAD_STARTED > "$1"' _ "$_inj_marker"
    bg_finish "bg-lib assign-fail probe" "$BG_PID" "$_inj_log"
  ) >/dev/null 2>&1 || _inj_rc=$?
  if [ "$_inj_rc" -eq 0 ]; then
    echo "FAIL: bg_finish unexpectedly succeeded when AssignProcessToJobObject failed" >&2
    cat "$_inj_log" >&2 || true
    exit 1
  fi
  if [ -e "$_inj_marker" ]; then
    echo "FAIL: workload started despite AssignProcessToJobObject failure" >&2
    exit 1
  fi
  if ! grep -q "winerr=5" "$_inj_log"; then
    echo "FAIL: missing preserved Win32 error (winerr=5) in job failure log:" >&2
    cat "$_inj_log" >&2 || true
    exit 1
  fi
  echo "[PASS] bg-lib Windows Job Object assign-failure fail-closed verified (rc=$_inj_rc, winerr=5, workload not started)"
}
if [ "$MODE" != "e2e" ]; then
verify_bg_win_job

seg_mark "bg-lib Job Object probes"
echo "=== [1/5] Windows ${WIN_ARCH} Environment & QBE (T_${WIN_QBE_T}) Build ==="
uname -a
"$CC" --version | head -n 1
CC="$CC" sh "$ROOT_DIR/scripts/build-qbe.sh" "$OUT_DIR/qbe.exe"
[ -s "$OUT_DIR/qbe.exe" ] || { echo "FAIL: [1/5] build-qbe.sh exited 0 without producing $OUT_DIR/qbe.exe" >&2; exit 1; }

seg_mark "[1/5] QBE build"
echo "=== [2/5] Build Win32 libpionrt.a & Run test_rt.c ==="
CC="$CC" sh "$ROOT_DIR/scripts/build-runtime.sh" --out-dir "$OUT_DIR" --cli

seg_mark "[2/5] runtime build"
# test_rt only depends on libpionrt.a: overlap it with the Stage 0 bootstrap below.
bg_task test_rt "test_rt (runtime unit + MT + TCP loopback)" sh -euc '
  CC="$1"
  RT_DIR="$2"
  OUT_DIR="$3"
  TMP_DIR="$4"
  "$CC" -std=c11 -O2 -Wall -Wextra -Werror -I"$RT_DIR" \
    "$RT_DIR/test_rt.c" "$RT_DIR/pion_cli.c" "$OUT_DIR/libpionrt.a" -lm -lws2_32 -o "$OUT_DIR/test_rt_win.exe"
  if ! "$OUT_DIR/test_rt_win.exe" > "$TMP_DIR/test_rt.out" 2>&1; then
    cat "$TMP_DIR/test_rt.out"
    exit 1
  fi
  cat "$TMP_DIR/test_rt.out"
  grep -q "tcp_loopback_mt (4 concurrent TCP clients on 127.0.0.1" "$TMP_DIR/test_rt.out" || {
    echo "FAIL: tcp_loopback_mt did not run the real 127.0.0.1 TCP loopback on Windows" >&2
    exit 1
  }
  "$OUT_DIR/test_rt_win.exe" --slab-subpage
  "$CC" -std=c11 -O2 -DPION_TEST_SCOPE_REAP_HOOK -Wall -Wextra -Werror -I"$RT_DIR" \
    "$RT_DIR/pion_rt.c" "$RT_DIR/pion_math.c" "$RT_DIR/pion_cli.c" "$RT_DIR/test_rt.c" -lm -lws2_32 -o "$OUT_DIR/test_rt_reap_win.exe"
  "$OUT_DIR/test_rt_reap_win.exe" --scope-reap
  "$OUT_DIR/test_rt_reap_win.exe" --slab-subpage
  "$CC" -std=c11 -O2 -Wall -Wextra -Werror -I"$RT_DIR" \
    '\''-DPION_RT_ALLOC_HEADER="test_alloc_hooks.h"'\'' \
    -DPION_RT_MALLOC=pion_test_hook_malloc \
    -DPION_RT_CALLOC=pion_test_hook_calloc \
    -DPION_RT_REALLOC=pion_test_hook_realloc \
    -DPION_RT_FREE=pion_test_hook_free \
    "$RT_DIR/pion_rt.c" "$RT_DIR/test_alloc_hooks.c" -lm -lws2_32 -o "$OUT_DIR/test_alloc_hooks_win.exe"
  "$OUT_DIR/test_alloc_hooks_win.exe"
  _EXTRA_HOOK_FLAGS='\''-DPION_RT_ALLOC_HEADER="test_alloc_hooks.h" -DPION_RT_MALLOC=pion_test_hook_malloc -DPION_RT_CALLOC=pion_test_hook_calloc -DPION_RT_REALLOC=pion_test_hook_realloc -DPION_RT_FREE=pion_test_hook_free'\''
  CC="$CC" PION_RT_EXTRA_CFLAGS="$_EXTRA_HOOK_FLAGS" \
    sh "$RT_DIR/../scripts/build-runtime.sh" --rt-lib "$OUT_DIR/libpionrt_hooks_win.a" --no-size-gate
  "$CC" -std=c11 -O2 -Wall -Wextra -Werror -I"$RT_DIR" \
    "$RT_DIR/test_alloc_hooks.c" "$OUT_DIR/libpionrt_hooks_win.a" -lm -lws2_32 -o "$OUT_DIR/test_alloc_hooks_archive_win.exe"
  "$OUT_DIR/test_alloc_hooks_archive_win.exe"
  "$CC" -std=c11 -O2 -ffp-contract=off -Wall -Wextra -Werror -I"$RT_DIR" \
    "$RT_DIR/test_simd.c" "$OUT_DIR/libpionrt_simd.a" -o "$OUT_DIR/test_simd_win.exe"
  "$OUT_DIR/test_simd_win.exe" || { echo "FAIL: test_simd_win.exe exited $?" >&2; exit 1; }
  if "$CC" -std=c11 -fsyntax-only -I"$RT_DIR" -DPION_RT_MALLOC=malloc "$RT_DIR/pion_rt.c" 2>/dev/null; then
    echo "FAIL: partial PION_RT_MALLOC override compiled without error" >&2
    exit 1
  fi
' test_rt "$CC" "$RT_DIR" "$OUT_DIR" "$TMP_DIR"

echo "=== [3/5] Native Windows ${WIN_ARCH} pionc Bootstrap from bootstrap/pionc-seed.ssa.gz ==="
SEED_SSA="$TMP_DIR/pionc-seed.ssa"
gzip -dc "$ROOT_DIR/bootstrap/pionc-seed.ssa.gz" > "$SEED_SSA"

T_B0="$(now_ms)"
# Direct PE/COFF .obj from QBE for both arm64_win and amd64_win (bypasses external assembler).
"$OUT_DIR/qbe.exe" -t "$WIN_QBE_T" --obj -o "$TMP_DIR/pionc_win.o" "$SEED_SSA"
T_BQ="$(now_ms)"
"$CC" "$TMP_DIR/pionc_win.o" "$OUT_DIR/libpionrt_cli.a" -lm -lws2_32 -Wl,--stack,16777216 -o "$OUT_DIR/pionc_win.exe"
T_B1="$(now_ms)"
PIONC_SIZE="$(wc -c < "$OUT_DIR/pionc_win.exe" | tr -d ' ')"
echo "Native Windows ${WIN_ARCH} pionc_win.exe: qbe=$((T_BQ - T_B0))ms, assemble+link=$((T_B1 - T_BQ))ms, size=${PIONC_SIZE} bytes"
"$OUT_DIR/pionc_win.exe" --version
seg_mark "[3/5] Stage 0 from the seed"
# test_rt (about 12-17 s, mostly one core) keeps running through Stage 3/4 and
# is joined after the fixed-point check below.

export PION_QBE="$OUT_DIR/qbe.exe"
export PION_RT_LIB="$OUT_DIR/libpionrt.a"
export PION_CACHE_DIR="$TMP_DIR/cas_win"
mkdir -p "$PION_CACHE_DIR"

echo "=== [3.5/5] Windows single-file smoke (check) before Stage 3 ==="
# Only `check` here: the seed's driver links without `-lws2_32`, so its `run`
# cannot link on Windows; `run` is exercised with the Stage 3 binary below.
"$OUT_DIR/pionc_win.exe" check --json "$ROOT_DIR/tests/frontend/ok_full.pion"
echo

echo "=== [4/5] Windows Native Self-Hosting Fixed-Point (Stage 3 == Stage 4) ==="
# The seed's driver predates amd64_win / arm64_win linking (it links `-lm
# -lpthread`, no `-lws2_32`, no `--stack`), so Stage 3 stops at the object and
# links it here with the same flags this tree's driver uses for Windows; Stage 4
# links itself.
T_S3_0="$(now_ms)"
# Seed driver may predate direct Windows COFF emission; emit SSA and lower via qbe --obj.
(cd "$ROOT_DIR" && PION_TARGET="$WIN_QBE_T" "$OUT_DIR/pionc_win.exe" build \
  --emit-ssa "$TMP_DIR/win_stage3.ssa" \
  compiler/src/core \
  compiler/src/cli)
"$OUT_DIR/qbe.exe" --strict-jnz -t "$WIN_QBE_T" --obj -o "$TMP_DIR/pionc_win_s3.o" "$TMP_DIR/win_stage3.ssa"
"$CC" "$TMP_DIR/pionc_win_s3.o" "$OUT_DIR/libpionrt_cli.a" -lm -lws2_32 -Wl,--stack,16777216 \
  -o "$TMP_DIR/pionc_win_s3.exe"
T_S3_1="$(now_ms)"
S3_SIZE="$(wc -c < "$TMP_DIR/pionc_win_s3.exe" | tr -d ' ')"
seg_mark "[4/5] Stage 3"
echo "Windows ${WIN_ARCH} native self-host Stage 3: build=$((T_S3_1 - T_S3_0))ms, binary=${S3_SIZE} bytes"

# This tree's driver links Windows with `-lws2_32 -Wl,--stack,16777216`: prove `run` end to end.
HELLO_OUT="$("$TMP_DIR/pionc_win_s3.exe" run "$ROOT_DIR/tests/e2e/hello.pion" | tr -d '\r')"
echo "pionc_win_s3 run hello -> $HELLO_OUT"
case "$HELLO_OUT" in
  *hello*) ;;
  *) echo "FAIL: pionc_win_s3 run hello.pion output mismatch: '$HELLO_OUT'" >&2; exit 1 ;;
esac
# Size ratchet (benchmarks/example-size.tsv): the floor every program pays here.
"$TMP_DIR/pionc_win_s3.exe" build --release -o "$TMP_DIR/hello_size.exe" "$ROOT_DIR/benchmarks/pion/hello.pion"
CC="$CC" sh "$ROOT_DIR/scripts/check-example-size.sh" hello "$TMP_DIR/hello_size.exe"
FSTRI_OUT="$(PION_FS_TRISTATE_DIR="$TMP_DIR" "$TMP_DIR/pionc_win_s3.exe" run "$ROOT_DIR/tests/e2e/fs_tristate_io.pion" | tr -d '\r')"
[ "$FSTRI_OUT" = "fs_tristate_io ok" ] || { echo "FAIL: fs_tristate_io Windows native mismatch: '$FSTRI_OUT'" >&2; exit 1; }
if command -v node >/dev/null 2>&1; then
  FSTRI_W_OUT="$(PION_FS_TRISTATE_DIR="$TMP_DIR" "$TMP_DIR/pionc_win_s3.exe" run --target wasm32 "$ROOT_DIR/tests/e2e/fs_tristate_io.pion" | tr -d '\r')"
  [ "$FSTRI_W_OUT" = "fs_tristate_io ok" ] || { echo "FAIL: fs_tristate_io Windows wasm32 mismatch: '$FSTRI_W_OUT'" >&2; exit 1; }
fi

if [ "$WIN_QBE_T" = arm64_win ]; then
  # p124 (arm64_win PE/COFF, unwind and native execution, incl. C++
  # exceptions through --seh frames) with this tree's Stage 3 compiler,
  # overlapped with Stage 4 and joined before the gate ends. The bootstrap
  # above already covers the whole compiler as arm64_win (P124_SKIP_SEED).
  mkdir -p "$TMP_DIR/p124_tmp"
  bg_task p124 "p124 arm64_win" env TMPDIR="$TMP_DIR/p124_tmp" PION_QBE="$OUT_DIR/qbe.exe" \
    PION_RT_LIB="$OUT_DIR/libpionrt.a" PION_CACHE_DIR="$TMP_DIR/cas_p124" P124_SKIP_SEED=1 \
    PION_REQUIRE_ARM64_WIN="${CI:+1}" \
    sh "$ROOT_DIR/tests/e2e/p124_arm64_win/run_e2e.sh" "$TMP_DIR/pionc_win_s3.exe"
fi

# Stage 4 runs with PION_TARGET unset to prove pionc_win_s3 auto-detects Windows -> amd64_win / arm64_win!
unset PION_TARGET || true
T_S4_0="$(now_ms)"
(cd "$ROOT_DIR" && PION_RT_LIB="$OUT_DIR/libpionrt_cli.a" PION_CACHE_DIR="$TMP_DIR/cas_win_s4" "$TMP_DIR/pionc_win_s3.exe" build \
  --emit-ssa "$TMP_DIR/win_stage4.ssa" \
  -o "$TMP_DIR/pionc_win_s4.exe" \
  compiler/src/core \
  compiler/src/cli)
T_S4_1="$(now_ms)"
S4_SIZE="$(wc -c < "$TMP_DIR/pionc_win_s4.exe" | tr -d ' ')"
echo "Windows ${WIN_ARCH} native self-host Stage 4: build=$((T_S4_1 - T_S4_0))ms, binary=${S4_SIZE} bytes"

S4_VER="$("$TMP_DIR/pionc_win_s4.exe" --version | tr -d '\r')"
echo "$S4_VER"
case "$S4_VER" in
  *"($WIN_QBE_T,"*) ;;
  *) echo "FAIL: Stage 4 pionc does not detect its host as $WIN_QBE_T: $S4_VER" >&2; exit 1 ;;
esac
FP_A=3
FP_B=4
if ! cmp -s "$TMP_DIR/win_stage3.ssa" "$TMP_DIR/win_stage4.ssa"; then
  echo "Stage 3 (seed) != Stage 4 (new codegen); running Stage 5 (pionc_win_s4.exe -> pionc_win_s5.exe) to verify Stage 4 == Stage 5 fixed-point"
  (cd "$ROOT_DIR" && PION_RT_LIB="$OUT_DIR/libpionrt_cli.a" PION_CACHE_DIR="$TMP_DIR/cas_win_s5" "$TMP_DIR/pionc_win_s4.exe" build \
    --emit-ssa "$TMP_DIR/win_stage5.ssa" \
    -o "$TMP_DIR/pionc_win_s5.exe" \
    compiler/src/core \
    compiler/src/cli)
  FP_A=4
  FP_B=5
fi
cmp "$TMP_DIR/win_stage${FP_A}.ssa" "$TMP_DIR/win_stage${FP_B}.ssa"
seg_mark "[4/5] Stage 4 (+ Stage 5 when the seed is stale)"
echo "[PASS] Windows ${WIN_ARCH} (${WIN_QBE_T}) Native Self-Hosting Fixed-Point (Stage ${FP_A} == Stage ${FP_B} SSA BIT-FOR-BIT IDENTICAL)!"
bg_task_join test_rt
seg_mark "test_rt join"
# The text assembly of both stages must be identical too: two more QBE runs over
# the whole compiler, overlapped with [5/5] and joined at its end.
bg_task fp_asm "Stage ${FP_A} == Stage ${FP_B} assembly" sh -euc '
  "$1" -t "$4" -o "$2.s" "$2.ssa" &
  PA=$!
  "$1" -t "$4" -o "$3.s" "$3.ssa" &
  PB=$!
  wait "$PA"
  wait "$PB"
  test -s "$2.s"
  cmp "$2.s" "$3.s"
' fp_asm "$OUT_DIR/qbe.exe" "$TMP_DIR/win_stage${FP_A}" "$TMP_DIR/win_stage${FP_B}" "$WIN_QBE_T"

# p124 (arm64_win) joins here on both the --bootstrap-only and the full path
bg_task_join p124

cp "$TMP_DIR/pionc_win_s4.exe" "$OUT_DIR/pionc_win.exe"
PIONC="$OUT_DIR/pionc_win.exe"

echo "=== [4.5/5] Windows Multi-Unit Parallel direct_obj build --release (no --emit-ssa) ==="
# Exercises the parallel `direct_obj && jobs > 1` `ssa_tmp/.pion_ws.*` write + concurrent
# `qbe.exe --obj-batch` path on Windows (caught by monoid#10057 when `_wfopen` leaked
# inheritable handles into sibling `CreateProcessA` children).
WIN_PAR_DIR="$TMP_DIR/win_par_units"
mkdir -p "$WIN_PAR_DIR/src"
WIN_PAR_EXPECTED="$(python3 - "$WIN_PAR_DIR/src" <<'PY'
import os, sys
src_dir = sys.argv[1]
tot = 0
for u in range(16):
    lines = []
    for k in range(30):
        lines.append(f"fn u{u}_f{k}(x : Int) -> Int {{ (x + {u * 31 + k}) * 3 - {k} }}\n")
        tot += ((2 + k) + (u * 31 + k)) * 3 - k
    lines.append(f"pub fn unit_sum_{u}(x : Int) -> Int {{\n  let mut s = 0\n")
    for k in range(30):
        lines.append(f"  s = s + u{u}_f{k}(x + {k})\n")
    lines.append("  s\n}\n")
    with open(os.path.join(src_dir, f"u{u:02d}.pion"), "w", encoding="utf-8") as f:
        f.write("".join(lines))
main_lines = ["pub fn main(world : World) -> Int {\n  let mut tot = 0\n"]
for u in range(16):
    main_lines.append(f"  tot = tot + unit_sum_{u}(2)\n")
main_lines.append('  io_println(world, "win_par_units=" + tot.to_string())\n  0\n}\n')
with open(os.path.join(src_dir, "main.pion"), "w", encoding="utf-8") as f:
    f.write("".join(main_lines))
print(tot)
PY
)"
for _round in 1 2; do
  PION_STRICT_PARALLEL=1 PION_CACHE_DIR="$TMP_DIR/cas_win_par_${_round}" "$PIONC" build --release --jobs 4 \
    -o "$WIN_PAR_DIR/app_${_round}.exe" "$WIN_PAR_DIR/src"
  WIN_PAR_OUT="$("$WIN_PAR_DIR/app_${_round}.exe" | tr -d '\r')"
  echo "  win_par_units round ${_round}: $WIN_PAR_OUT (expected win_par_units=$WIN_PAR_EXPECTED)"
  if [ "$WIN_PAR_OUT" != "win_par_units=$WIN_PAR_EXPECTED" ]; then
    echo "FAIL: win_par_units round ${_round} mismatch: got '$WIN_PAR_OUT', expected 'win_par_units=$WIN_PAR_EXPECTED'" >&2
    exit 1
  fi
done
echo "[PASS] Windows ${WIN_ARCH} (${WIN_QBE_T}) multi-unit parallel direct_obj build --release (2/2 fresh CAS)"
seg_mark "[4.5/5] multi-unit parallel build"

if [ "$MODE" = "bootstrap" ]; then
  bg_task_join fp_asm

  echo "[PASS] Windows ${WIN_ARCH} (${WIN_QBE_T}) Stage ${FP_A} == Stage ${FP_B} ASM BIT-FOR-BIT IDENTICAL"
  echo "ALL WINDOWS ${WIN_ARCH} (${WIN_QBE_T}) BOOTSTRAP GATES PASSED!"
  GATE_ELAPSED_S=$(( ($(now_ms) - T_GATE_START) / 1000 ))
  echo "test-windows.sh --bootstrap-only duration: ${GATE_ELAPSED_S}s"
  if [ "$GATE_ELAPSED_S" -gt 60 ]; then
    if [ "${GITHUB_ACTIONS:-}" = "true" ]; then
      echo "::warning title=CI duration > 60s::test-windows.sh --bootstrap-only took ${GATE_ELAPSED_S}s (target <= 60s, hard timeout 180s)"
    fi
    echo "[WARN] test-windows.sh --bootstrap-only took ${GATE_ELAPSED_S}s (> 60s target)"
  fi
  exit 0
fi
else
  PIONC="$OUT_DIR/pionc_win.exe"
  [ -x "$PIONC" ] || { echo "FAIL: --e2e-only requires prebuilt $PIONC" >&2; exit 1; }
  [ -x "$OUT_DIR/qbe.exe" ] || { echo "FAIL: --e2e-only requires prebuilt $OUT_DIR/qbe.exe" >&2; exit 1; }
  export PION_QBE="$OUT_DIR/qbe.exe"
  export PION_RT_LIB="$OUT_DIR/libpionrt.a"
  export PION_CACHE_DIR="$TMP_DIR/cas_win"
  mkdir -p "$PION_CACHE_DIR"
fi

seg_mark "before [5/5]"
echo "=== [5/5] Native Windows x86_64 pionc: core / std / e2e / V1 Benchmark Checksums ==="
# In GitHub Actions (180s hard cap), GitHub's Ctrl+C cancellation on Windows
# kills cmd.exe/sh before EXIT/TERM traps can flush background logs. Arm a
# non-terminating diagnostic watchdog at job_elapsed=170s (~7s before hard
# cancel) that ONLY dumps active background logs, MSVC traces and test events to stderr
# without killing the script (eliminating any risk of false-green exit 0 or
# prematurely killing a slow 171-179s passing run).
if [ "${GITHUB_ACTIONS:-}" = "true" ] && [ -n "${JOB_START_EPOCH:-}" ] && command -v python3 >/dev/null 2>&1; then
  _WD_TMP="$(cygpath -w "$TMP_DIR" 2>/dev/null || printf '%s' "$TMP_DIR")"
  python3 "$ROOT_DIR/scripts/bg-tasks-watchdog.py" "$JOB_START_EPOCH" "$_WD_TMP" "${PION_WIN_DEADLINE_SECS:-170}" \
    win_msvc_cstub_1.trace std_units.events &
  DEADLINE_PID="$!"
fi
# PION_WIN_CPU_SAMPLE=1 (off by default): every core's busy share every 2 s
# (typeperf) from here to the join, summarised as `[CPU_SAMPLE]` lines there.
CPU_SAMPLER_PID=""
if [ "${PION_WIN_CPU_SAMPLE:-0}" = 1 ] && command -v typeperf.exe >/dev/null 2>&1; then
  CPU_SAMPLE_T0="$(gate_s "$(gate_ms)")"
  MSYS_NO_PATHCONV=1 typeperf.exe '\Processor(*)\% Processor Time' -si 2 > "$TMP_DIR/cpu_sample.csv" 2>/dev/null &
  CPU_SAMPLER_PID="$!"
fi
# The long, independent steps overlap the rest of [5/5]: p98 (two
# >65,279-section COFF big-obj assemblies), p120 (Win64 xmm6..xmm15 ABI + COFF
# unwind + seed frame validation), the core unit tests and the std e2e runs;
# all are joined before the benchmarks. The std e2e steps share the gate's CAS
# ($PION_CACHE_DIR, also used by the std unit tests below) so a std package
# and its dependencies are compiled once per key, not once per step: concurrent
# pionc processes may share one CAS (atomic staging + kernel file locks, SPEC.md
# "Decoupled dependency caches"), and none of these steps asserts CAS hits or
# misses on it (the ones that do use their own directories).
# The background-step registry itself, on the failure/hang paths a green run
# never takes (Windows Job Objects here; POSIX in the Linux bootstrap job).
bg_task bg_tasks_selftest "scripts/test-bg-tasks.sh" sh "$ROOT_DIR/scripts/test-bg-tasks.sh"
# setup-pion fetch/publish cases only a real Windows host can check (a pionc.exe stand-in
# downloaded, verified, unpacked, self-tested and moved into place; a wrong-platform package
# refused; hung self-tests and a hung publisher build killed through their job objects; the rest
# of that section runs in the Linux lint step). It runs only when one of its inputs changed
# (scripts/test-setup-pion-ci.sh TOOLCHAIN_INPUTS, minus TOOLCHAIN_WINDOWS_SKIPS); then it takes
# 15-24 s on these runners (13 runs, 2026-12-10; most of it waiting on its own short timeouts),
# 30 s on a runner 1.5x slow, and prints its slowest cases ([CASE_TIME]). The 60 s cap is a hang
# watchdog, not a speed budget: it fails a hang here with its log instead of running the job into
# its 180 s cap, tolerates a runner about 2.7x slow (Windows test-step time ratios: p99 2.02) and
# costs no wall time, since the ~70 s foreground it overlaps is longer. bg_task, not bg_task_low:
# it asserts wall-clock bounds, which a starved process would miss.
bg_task setup_pion_tc "scripts/test-setup-pion-ci.sh (toolchain, Windows cases)" env PION_SETUP_TEST_ONLY=toolchain-windows PION_SETUP_TEST_DEADLINE_S=60 sh "$ROOT_DIR/scripts/test-setup-pion-ci.sh"
bg_task_low p98 "tests/e2e/p98_section_gc/run_e2e.sh" sh "$ROOT_DIR/tests/e2e/p98_section_gc/run_e2e.sh" "$PIONC"
# Compile-time builtins (include_str / include_bytes / pkg_version / build_define):
# Windows path forms, device names, CRLF, blob objects and section GC on PE/COFF.
# The script runs a Windows sample (its header and ACCEPT list say which rows
# are left to macOS and Linux). CPU-bound and off the critical path: below
# normal priority, like p98.
bg_task_low embed "tests/e2e/embed_build_info/run_e2e.sh" sh "$ROOT_DIR/tests/e2e/embed_build_info/run_e2e.sh" "$PIONC"
mkdir -p "$TMP_DIR/p120_tmp"
if [ "${CI:-}" = "true" ] || [ "${CI:-}" = "1" ]; then
  bg_task_low p120 "tests/e2e/p120_win64_xmm_callee_saved/run_e2e.sh" env TMPDIR="$TMP_DIR/p120_tmp" PION_REQUIRE_COFF=1 PION_REQUIRE_PE_LINK=1 \
    sh "$ROOT_DIR/tests/e2e/p120_win64_xmm_callee_saved/run_e2e.sh" "$PIONC"
else
  bg_task_low p120 "tests/e2e/p120_win64_xmm_callee_saved/run_e2e.sh" env TMPDIR="$TMP_DIR/p120_tmp" \
    sh "$ROOT_DIR/tests/e2e/p120_win64_xmm_callee_saved/run_e2e.sh" "$PIONC"
fi
bg_task_low link_test "tests/e2e/p_link_test_section/run_e2e.sh" sh "$ROOT_DIR/tests/e2e/p_link_test_section/run_e2e.sh" "$PIONC"
# Thread ownership of mutable globals and of borrowed C export parameters end to
# end on Windows threads: Pion objects built by this pionc, C hosts linked by $CC
# against $PION_RT_LIB (the fixtures of mut_global_mt_owned/run_e2e.sh [4/6] and
# [6/6]); test_rt above only covers the runtime calls themselves.
bg_task_low mgo_win "tests/e2e/mut_global_mt_owned/run_windows.sh" env CC="$CC" \
  sh "$ROOT_DIR/tests/e2e/mut_global_mt_owned/run_windows.sh" "$PIONC"
bg_task_low core_test "compiler core unit tests" env PION_CACHE_DIR="$TMP_DIR/cas_core" \
  sh "$ROOT_DIR/scripts/core-test.sh" "$PIONC"
if command -v openssl >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1; then
  bg_task tls "std/tls e2e" \
    sh "$ROOT_DIR/std/tls/e2e/run_e2e.sh" "$PIONC"
  # Certificate verification (untrusted, wrong host, expired) beside the client
  # e2e, not after it, on its own CAS.
  bg_task tls_verify "std/tls verify e2e" env PION_CACHE_DIR="$TMP_DIR/cas_tls_verify" \
    sh "$ROOT_DIR/std/tls/e2e/run_verify_e2e.sh" "$PIONC"
fi
# std/os + std/proc inherit mode: UTF-16 argv/env, binary stdin, ConPTY isatty,
# console Ctrl+Break, supervisor 128 + sig, exec_inherit stdio; then the
# std/proc app (exec_replace, spawn_detached, Stdio, pid_*, look_path) and
# std/term under ConPTY, sequentially on the same CAS.
# Stress loops (std/os, std/term, std/proc) only on a pull request whose
# branch names the package: scripts/e2e-stress-env.sh (it exports the
# switches, which the step inherits).
. "$ROOT_DIR/scripts/e2e-stress-env.sh"
pion_e2e_stress_env
bg_task os "std/os + std/proc + std/term e2e" \
  sh -eu -c 'for PKG in os proc term; do T0=$(date +%s); sh "$1/std/$PKG/e2e/run_e2e.sh" "$2"; echo "[SUB_TIME] std/$PKG e2e: $(( $(date +%s) - T0 ))s"; done' \
  sh "$ROOT_DIR" "$PIONC"
# Every other std/<pkg>/e2e/run_e2e.sh, one after another in one background
# job (scripts/std-pkgs.sh e2e-windows-rest; std/fs today: rm -rf / cp -r /
# find, read-only files, streaming hash, LockFileEx raced between processes),
# except std/json: its e2e alone took 36-52 s on Windows (4 s on macOS) and,
# chained behind the others, ended the chain at up to +93 s. It runs in a
# background step of its own (own temp dir and CAS); it stays on every pull
# request because it has failed on Windows alone (Linux and macOS green).
STD_E2E_CHAIN=""
STD_E2E_JSON=""
for _p in $STD_E2E_REST; do
  case "$_p" in
    std/json) STD_E2E_JSON="$_p" ;;
    *) STD_E2E_CHAIN="$STD_E2E_CHAIN $_p" ;;
  esac
done
bg_task std_rest "std e2e ($(echo $STD_E2E_CHAIN))" \
  sh -eu -c 'R="$1"; P="$2"; shift 2; for PKG in "$@"; do T0=$(date +%s); sh "$R/$PKG/e2e/run_e2e.sh" "$P"; echo "[SUB_TIME] $PKG e2e: $(( $(date +%s) - T0 ))s"; done' \
  sh "$ROOT_DIR" "$PIONC" $STD_E2E_CHAIN
if [ -n "$STD_E2E_JSON" ]; then
  bg_task std_json "std e2e (std/json)" sh "$ROOT_DIR/std/json/e2e/run_e2e.sh" "$PIONC"
fi
if command -v openssl >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1; then
  # std/fetch over loopback (Schannel has no server side: HTTPS cases skipped).
  bg_task fetch "std/fetch e2e" \
    sh "$ROOT_DIR/std/fetch/e2e/run_e2e.sh" "$PIONC"
fi

# run_msvc_cstub_job.sh is written and launched here in Wave 1 (alongside
# p144 [1/4]) because both use isolated temp dirs/CAS and used to tail 10-22 s
# past everything else when held back until after std unit tests.
# MSVC INCLUDE/LIB/PATH and VS/Windows Kits variables are discovered directly in
# Python (~40-450 ms instead of 5-41 s for vcvars64.bat), falling back to
# vcvars64.bat only if the standard layout is absent.
# Tradeoff: vcvars64.bat itself is not exercised on standard CI runners; pionc
# only inspects LIB/LINK/_LINK_/CL/_CL_ and whitelists system LIB roots by
# path prefix (`cas.pion:cas_is_windows_system_lib_dir`), matching vcvars64.bat.
cat <<'MSVCEOF' > "$TMP_DIR/run_msvc_cstub_job.sh"
#!/bin/sh
set -eu
TMP_DIR="$1"
ROOT_DIR="$2"
PIONC="$3"
PION_QBE="$4"

VSWHERE="/c/Program Files (x86)/Microsoft Visual Studio/Installer/vswhere.exe"
VS_PATH_WIN=""
VS_PATH_U=""
VS_VCVARS_POSIX=""
if [ -x "$VSWHERE" ]; then
  VS_PATH_WIN="$("$VSWHERE" -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath 2>/dev/null | tr -d '\r' || true)"
  if [ -n "$VS_PATH_WIN" ]; then
    VS_PATH_U="$(cygpath -u "$VS_PATH_WIN")"
    if [ -f "$VS_PATH_U/VC/Auxiliary/Build/vcvars64.bat" ]; then
      VS_VCVARS_POSIX="$VS_PATH_U/VC/Auxiliary/Build/vcvars64.bat"
    fi
  fi
fi
LLVM_BIN_POSIX=""
if [ -x "/c/Program Files/LLVM/bin/clang.exe" ] && [ -x "/c/Program Files/LLVM/bin/clang++.exe" ]; then
  LLVM_BIN_POSIX="/c/Program Files/LLVM/bin"
elif [ -n "$VS_PATH_U" ] && [ -x "$VS_PATH_U/VC/Tools/Llvm/x64/bin/clang.exe" ] && [ -x "$VS_PATH_U/VC/Tools/Llvm/x64/bin/clang++.exe" ]; then
  LLVM_BIN_POSIX="$VS_PATH_U/VC/Tools/Llvm/x64/bin"
fi
if [ -z "$LLVM_BIN_POSIX" ] || [ -z "$VS_VCVARS_POSIX" ]; then
  if [ "${CI:-}" = "true" ] || [ "${GITHUB_ACTIONS:-}" = "true" ]; then
    echo "FAIL: Windows CI requires LLVM clang/clang++ and VS vcvars64.bat (llvm_bin=${LLVM_BIN_POSIX:-none} vcvars=${VS_VCVARS_POSIX:-none} vs_path=${VS_PATH_U:-none})" >&2
    exit 1
  fi
  echo "[SKIP] Windows parallel cstub CAS (LLVM clang/clang++ MSVC not installed on this host)"
  exit 0
fi

MSVC_CS_WS="$TMP_DIR/win_msvc_cstub_ws"
MSVC_CS_CAS="$TMP_DIR/cas_win_msvc_cstub"
mkdir -p "$MSVC_CS_WS/msvc_host/src" "$MSVC_CS_WS/msvc_host/compat" "$MSVC_CS_WS/msvc_host/native" \
         "$MSVC_CS_WS/msvc_app/src" "$MSVC_CS_CAS"
cat <<'EOF' > "$MSVC_CS_WS/msvc_host/compat/compat_hdr.h"
#define COMPAT_BASE 100
EOF
cat <<'EOF' > "$MSVC_CS_WS/msvc_host/native/native_hdr.h"
#define NATIVE_BASE 200
EOF
cat <<'EOF' > "$MSVC_CS_WS/msvc_host/compat/c1.c"
#include <stdint.h>
#include "pion_rt.h"
#include "compat_hdr.h"
int32_t msvc_c1(void) { return COMPAT_BASE + 1; }
EOF
cat <<'EOF' > "$MSVC_CS_WS/msvc_host/native/m1.cpp"
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
#include <d3d11.h>
#include <vector>
#include <cstdint>
#include "compat_hdr.h"
#include "native_hdr.h"
extern "C" int32_t msvc_p1(void) {
  D3D11_VIEWPORT vp = {};
  vp.Width = (float)(NATIVE_BASE + 10);
  std::vector<int32_t> v;
  v.push_back((int32_t)vp.Width);
  v.push_back(GetCurrentProcessId() != 0 ? 1 : 0);
  return v[0] + v[1];
}
EOF
cat <<'EOF' > "$MSVC_CS_WS/msvc_host/native/m2.cpp"
#include <vector>
#include <cstdint>
#include "native_hdr.h"
extern "C" int32_t msvc_p2(void) {
  std::vector<int32_t> v;
  v.push_back(NATIVE_BASE);
  v.push_back(20);
  v.push_back(2);
  return v[0] + v[1] + v[2];
}
EOF
cat <<'EOF' > "$MSVC_CS_WS/msvc_host/native/m3.c"
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdint.h>
#include "compat_hdr.h"
#include "native_hdr.h"
int32_t msvc_c3(void) {
  return COMPAT_BASE + NATIVE_BASE + (GetCurrentProcessId() != 0 ? 3 : 0);
}
EOF
cat <<'EOF' > "$MSVC_CS_WS/msvc_host/pion.toml"
[package]
name = "msvc_host"
version = "0.1.0"

[link.windows]
c_sources = ["compat/c1.c", "native/m1.cpp", "native/m2.cpp", "native/m3.c"]
cc_flags = ["-O2", "-Icompat", "-Inative", "-D_ALLOW_COMPILER_AND_STL_VERSION_MISMATCH"]
EOF
cat <<'EOF' > "$MSVC_CS_WS/msvc_host/src/lib.pion"
extern "C" fn msvc_c1() -> Int = "msvc_c1"
extern "C" fn msvc_p1() -> Int = "msvc_p1"
extern "C" fn msvc_p2() -> Int = "msvc_p2"
extern "C" fn msvc_c3() -> Int = "msvc_c3"

pub fn host_sum() -> Int {
  msvc_c1() + msvc_p1() + msvc_p2() + msvc_c3()
}
EOF
cat <<'EOF' > "$MSVC_CS_WS/msvc_app/app_c.c"
#include <stdint.h>
int32_t msvc_app_c(void) { return 99; }
EOF
cat <<'EOF' > "$MSVC_CS_WS/msvc_app/pion.toml"
[package]
name = "msvc_app"
version = "0.1.0"

[dependencies]
msvc_host = { path = "../msvc_host" }

[link]
c_sources = ["app_c.c"]
cc_flags = ["-O2"]
EOF
cat <<'EOF' > "$MSVC_CS_WS/msvc_app/src/main.pion"
import "msvc_host"

extern "C" fn msvc_app_c() -> Int = "msvc_app_c"

pub fn msvc_total() -> Int {
  msvc_host::host_sum() + msvc_app_c()
}

pub fn main(w : World) -> Int {
  io_println(w, "msvc_cstub=" + msvc_total().to_string())
  0
}
EOF
# A package whose c_sources name no optimization level: `--release` adds
# pionc's default for them (-Os; /O1 for cl.exe / clang-cl).
mkdir -p "$MSVC_CS_WS/msvc_plain/src"
cat <<'EOF' > "$MSVC_CS_WS/msvc_plain/plain_c.c"
#include <stdint.h>
int32_t msvc_plain_c(void) { return 99; }
EOF
cat <<'EOF' > "$MSVC_CS_WS/msvc_plain/pion.toml"
[package]
name = "msvc_plain"
version = "0.1.0"

[link]
c_sources = ["plain_c.c"]
EOF
cat <<'EOF' > "$MSVC_CS_WS/msvc_plain/src/main.pion"
extern "C" fn msvc_plain_c() -> Int = "msvc_plain_c"

pub fn main(w : World) -> Int {
  io_println(w, "msvc_plain=" + msvc_plain_c().to_string())
  0
}
EOF
cat <<'EOF' > "$MSVC_CS_WS/msvc_app/src/msvc_test.pion"
test "msvc_cstub_ok" {
  debug_assert(msvc_total() == 936, "msvc_cstub_ok")
}
EOF

VCVARS_WIN="$(cygpath -w "$VS_VCVARS_POSIX")"
LLVM_BIN_WIN="$(cygpath -w "$LLVM_BIN_POSIX")"
RT_DIR_WIN="$(cygpath -w "$ROOT_DIR/runtime")"
PIONC_WIN="$(cygpath -w "$PIONC")"
QBE_WIN="$(cygpath -w "$PION_QBE")"
MSVC_CAS_WIN="$(cygpath -w "$MSVC_CS_CAS")"
MSVC_APP_WIN="$(cygpath -w "$MSVC_CS_WS/msvc_app")"
MSVC_EXE1_WIN="$(cygpath -w "$TMP_DIR/win_msvc_cstub_1.exe")"
MSVC_EXE2_WIN="$(cygpath -w "$TMP_DIR/win_msvc_cstub_2.exe")"
MSVC_EXE3_WIN="$(cygpath -w "$TMP_DIR/win_msvc_cstub_3.exe")"
MSVC_EXE4_WIN="$(cygpath -w "$TMP_DIR/win_msvc_cstub_4.exe")"
MSVC_EXE5_WIN="$(cygpath -w "$TMP_DIR/win_msvc_cstub_5.exe")"
MSVC_EXE6_WIN="$(cygpath -w "$TMP_DIR/win_msvc_plain_rel.exe")"
MSVC_PLAIN_WIN="$(cygpath -w "$MSVC_CS_WS/msvc_plain")"
MSVC_CAS6_WIN="$(cygpath -w "$TMP_DIR/cas_win_msvc_plain")"
MSVC_TR1_WIN="$(cygpath -w "$TMP_DIR/win_msvc_cstub_1.trace")"
MSVC_TR2_WIN="$(cygpath -w "$TMP_DIR/win_msvc_cstub_2.trace")"
MSVC_TR3_WIN="$(cygpath -w "$TMP_DIR/win_msvc_cstub_3.trace")"
MSVC_TR4_WIN="$(cygpath -w "$TMP_DIR/win_msvc_cstub_4.trace")"
MSVC_TR5_WIN="$(cygpath -w "$TMP_DIR/win_msvc_cstub_5.trace")"
MSVC_TRT_WIN="$(cygpath -w "$TMP_DIR/win_msvc_cstub_test.trace")"
MSVC_TOUT_WIN="$(cygpath -w "$TMP_DIR/win_msvc_cstub_test.out")"
CUSTOM_LIB_DIR="$TMP_DIR/custom_win_lib"
mkdir -p "$CUSTOM_LIB_DIR"
CUSTOM_LIB_WIN="$(cygpath -w "$CUSTOM_LIB_DIR")"
MSVC_ENV_BAT="$TMP_DIR/msvc_env.bat"
MSVC_ENV_BAT_WIN="$(cygpath -w "$MSVC_ENV_BAT")"
python3 - "$VS_PATH_WIN" "$VCVARS_WIN" "$MSVC_ENV_BAT_WIN" <<'PYENV'
import datetime, os, sys, time

vs_path, vcvars_win, out_bat = sys.argv[1:]

def ver_key(name):
    parts = []
    for p in name.split("."):
        try:
            parts.append((0, int(p)))
        except ValueError:
            parts.append((1, p))
    return parts

def discover_msvc_direct(vs_root):
    msvc_base = os.path.join(vs_root, "VC", "Tools", "MSVC")
    if not os.path.isdir(msvc_base):
        return None, f"no_msvc_base:{msvc_base}"
    msvc_vers = sorted(os.listdir(msvc_base), key=ver_key, reverse=True)
    default_txt = os.path.join(vs_root, "VC", "Auxiliary", "Build", "Microsoft.VCToolsVersion.default.txt")
    if os.path.isfile(default_txt):
        try:
            with open(default_txt, "r", encoding="utf-8", errors="ignore") as df:
                def_ver = df.read().strip()
            if def_ver and def_ver in msvc_vers:
                msvc_vers = [def_ver] + [v for v in msvc_vers if v != def_ver]
        except OSError:
            pass
    msvc_dir = None
    for v in msvc_vers:
        cand = os.path.join(msvc_base, v)
        if (os.path.isfile(os.path.join(cand, "include", "vcruntime.h"))
                and os.path.isfile(os.path.join(cand, "lib", "x64", "libcmt.lib"))):
            msvc_dir = cand
            break
    if not msvc_dir:
        return None, f"no_msvc_ver:{msvc_vers[:3]}"
    kits_root = None
    for base in (r"C:\Program Files (x86)\Windows Kits\10", r"C:\Program Files\Windows Kits\10"):
        if os.path.isdir(os.path.join(base, "Include")) and os.path.isdir(os.path.join(base, "Lib")):
            kits_root = base
            break
    if not kits_root:
        return None, "no_windows_kits_10"
    sdk_ver = None
    for v in sorted(os.listdir(os.path.join(kits_root, "Include")), key=ver_key, reverse=True):
        inc_v = os.path.join(kits_root, "Include", v)
        lib_v = os.path.join(kits_root, "Lib", v)
        if (os.path.isfile(os.path.join(inc_v, "ucrt", "stdio.h"))
                and os.path.isfile(os.path.join(inc_v, "um", "d3d11.h"))
                and os.path.isdir(os.path.join(lib_v, "ucrt", "x64"))
                and os.path.isdir(os.path.join(lib_v, "um", "x64"))):
            sdk_ver = v
            break
    if not sdk_ver:
        return None, "no_sdk_ver"
    inc_dirs = [os.path.join(msvc_dir, "include")]
    atlmfc_inc = os.path.join(msvc_dir, "atlmfc", "include")
    if os.path.isdir(atlmfc_inc):
        inc_dirs.append(atlmfc_inc)
    for sub in ("ucrt", "shared", "um", "winrt", "cppwinrt"):
        d = os.path.join(kits_root, "Include", sdk_ver, sub)
        if os.path.isdir(d):
            inc_dirs.append(d)
    lib_dirs = [os.path.join(msvc_dir, "lib", "x64")]
    atlmfc_lib = os.path.join(msvc_dir, "atlmfc", "lib", "x64")
    if os.path.isdir(atlmfc_lib):
        lib_dirs.append(atlmfc_lib)
    lib_dirs.append(os.path.join(kits_root, "Lib", sdk_ver, "ucrt", "x64"))
    lib_dirs.append(os.path.join(kits_root, "Lib", sdk_ver, "um", "x64"))
    msvc_bin = os.path.join(msvc_dir, "bin", "Hostx64", "x64")
    vs_slash = vs_root.rstrip("\\/") + "\\"
    vc_slash = msvc_dir.rstrip("\\/") + "\\"
    kits_slash = kits_root.rstrip("\\/") + "\\"
    sdk_slash = sdk_ver.rstrip("\\/") + "\\"
    return (
        ";".join(inc_dirs),
        ";".join(lib_dirs),
        msvc_bin if os.path.isdir(msvc_bin) else "",
        vs_slash,
        vc_slash,
        kits_slash,
        sdk_slash,
        sdk_ver,
    ), None

t0 = time.perf_counter()
res, reason = discover_msvc_direct(vs_path)
dt_ms = (time.perf_counter() - t0) * 1000.0
now = datetime.datetime.now().strftime("%H:%M:%S.%f")[:-4]
def bat_esc(s):
    return s.replace("%", "%%")

with open(out_bat, "w", encoding="utf-8") as f:
    if res is not None and all('"' not in x and "\n" not in x and "\r" not in x for x in res):
        inc, lib, msvc_bin, vs_slash, vc_slash, kits_slash, sdk_slash, sdk_ver = res
        print(f"[MSVC_TIMER] env_direct {now} ({dt_ms:.0f}ms)", flush=True)
        f.write(f'set "VSINSTALLDIR={bat_esc(vs_slash)}"\r\n')
        f.write(f'set "VCToolsInstallDir={bat_esc(vc_slash)}"\r\n')
        f.write(f'set "WindowsSdkDir={bat_esc(kits_slash)}"\r\n')
        f.write(f'set "WindowsSDKVersion={bat_esc(sdk_slash)}"\r\n')
        f.write(f'set "UniversalCRTSdkDir={bat_esc(kits_slash)}"\r\n')
        f.write(f'set "UCRTVersion={bat_esc(sdk_ver)}"\r\n')
        f.write(f'set "INCLUDE={bat_esc(inc)}"\r\n')
        f.write(f'set "LIB={bat_esc(lib)}"\r\n')
        if msvc_bin:
            f.write(f'set "PATH={bat_esc(msvc_bin)};%PATH%"\r\n')
    else:
        print(f"[MSVC_TIMER] env_vcvars64({reason}) {now} ({dt_ms:.0f}ms)", flush=True)
        f.write('set "VSCMD_SKIP_SENDTELEMETRY=1"\r\n')
        f.write(f'call "{bat_esc(vcvars_win)}" >nul || exit /b 1\r\n')
PYENV
MSVC_BAT="$TMP_DIR/run_msvc_cstub.bat"
cat <<EOF > "$MSVC_BAT"
@echo off
echo [MSVC_TIMER] bat_start %TIME%
call "${MSVC_ENV_BAT_WIN}" || exit /b 1
echo [MSVC_TIMER] after_env %TIME%
set "ORIG_LIB=%LIB%"
set "PATH=${LLVM_BIN_WIN};%PATH%"
set "CC=${LLVM_BIN_WIN}\clang.exe"
set "CXX=${LLVM_BIN_WIN}\clang++.exe"
set "PION_WIN_ABI=msvc"
set "CPATH=${RT_DIR_WIN}"
set "PION_CAS_TRACE=1"
set "PION_CACHE_DIR=${MSVC_CAS_WIN}"
set "PION_QBE=${QBE_WIN}"
set "PION_RT_LIB="
set "_LINK_="
"${PIONC_WIN}" build --jobs 2 -o "${MSVC_EXE1_WIN}" "${MSVC_APP_WIN}" 2>"${MSVC_TR1_WIN}" || exit /b 11
echo [MSVC_TIMER] after_build1 %TIME%
"${PIONC_WIN}" build --jobs 2 -o "${MSVC_EXE2_WIN}" "${MSVC_APP_WIN}" 2>"${MSVC_TR2_WIN}" || exit /b 12
echo [MSVC_TIMER] after_build2 %TIME%
"${PIONC_WIN}" test "${MSVC_APP_WIN}" >"${MSVC_TOUT_WIN}" 2>"${MSVC_TRT_WIN}" || exit /b 13
echo [MSVC_TIMER] after_test %TIME%
set "LIB=${CUSTOM_LIB_WIN};%ORIG_LIB%"
"${PIONC_WIN}" build --jobs 2 -o "${MSVC_EXE3_WIN}" "${MSVC_APP_WIN}" 2>"${MSVC_TR3_WIN}" || exit /b 14
echo [MSVC_TIMER] after_build3_custom_lib %TIME%
set "LIB=%ORIG_LIB%"
set "_LINK_=/NOLOGO"
"${PIONC_WIN}" build --jobs 2 -o "${MSVC_EXE4_WIN}" "${MSVC_APP_WIN}" 2>"${MSVC_TR4_WIN}" || exit /b 15
echo [MSVC_TIMER] after_build4_link_env %TIME%
set "_LINK_="
set "LIB=%ORIG_LIB%;C:\Program Files\LLVM\lib_winlib_miss_probe"
"${PIONC_WIN}" build --jobs 2 -o "${MSVC_EXE5_WIN}" "${MSVC_APP_WIN}" 2>"${MSVC_TR5_WIN}" || exit /b 16
echo [MSVC_TIMER] after_build5_winlib_miss %TIME%
set "LIB=%ORIG_LIB%"
set "PION_CACHE_DIR=${MSVC_CAS6_WIN}"
"${PIONC_WIN}" build --release -o "${MSVC_EXE6_WIN}" "${MSVC_PLAIN_WIN}" 2>nul || exit /b 17
echo [MSVC_TIMER] after_build6_release_default_opt %TIME%
EOF
MSVC_BAT_WIN="$(cygpath -w "$MSVC_BAT")"
MSVC_RC=0
# The cold build's trace lines with the second each appeared (`[MSVC_TRACE_T]`):
# where its 13-60 s go (per compile unit, link) without changing what it runs.
: > "$TMP_DIR/win_msvc_cstub_1.trace"
python3 - "$TMP_DIR/win_msvc_cstub_1.trace" "$TMP_DIR/msvc_trace_stop" > "$TMP_DIR/msvc_trace_t.log" 2>&1 <<'PYEOF' &
import os, sys, time
path, stop = sys.argv[1], sys.argv[2]
t0, pos, buf = time.time(), 0, b""
while True:
    done = os.path.exists(stop)
    try:
        with open(path, "rb") as f:
            f.seek(pos)
            chunk = f.read()
    except OSError:
        chunk = b""
    pos += len(chunk)
    buf += chunk
    *lines, buf = buf.split(b"\n")
    for l in lines:
        print("[MSVC_TRACE_T] +%.1fs %s" % (time.time() - t0, l.decode("utf-8", "replace").rstrip()[:160]), flush=True)
    if done:
        break
    time.sleep(0.2)
PYEOF
MSVC_TRACE_PID="$!"
# (the poller stops on its own once the stop file exists: an early exit of this
# step creates it too, so nothing outlives the step)
trap ': > "$TMP_DIR/msvc_trace_stop"; kill "$MSVC_TRACE_PID" 2>/dev/null || true' EXIT
MSYS_NO_PATHCONV=1 cmd.exe /c "$MSVC_BAT_WIN" || MSVC_RC=$?
: > "$TMP_DIR/msvc_trace_stop"
wait "$MSVC_TRACE_PID" 2>/dev/null || true
trap - EXIT
cat "$TMP_DIR/msvc_trace_t.log" 2>/dev/null || true
echo "=== [WIN_CSTUB_PAR MSVC] cold build trace ==="
cat "$TMP_DIR/win_msvc_cstub_1.trace" 2>/dev/null || true
echo "=== [WIN_CSTUB_PAR MSVC] warm build trace ==="
cat "$TMP_DIR/win_msvc_cstub_2.trace" 2>/dev/null || true
echo "=== [WIN_CSTUB_PAR MSVC] warm test trace ==="
cat "$TMP_DIR/win_msvc_cstub_test.trace" 2>/dev/null || true
echo "=== [WIN_CSTUB_PAR MSVC] custom LIB build trace ==="
cat "$TMP_DIR/win_msvc_cstub_3.trace" 2>/dev/null || true
echo "=== [WIN_CSTUB_PAR MSVC] _LINK_ env build trace ==="
cat "$TMP_DIR/win_msvc_cstub_4.trace" 2>/dev/null || true
echo "=== [WIN_CSTUB_PAR MSVC] switched whitelisted LIB build trace ==="
cat "$TMP_DIR/win_msvc_cstub_5.trace" 2>/dev/null || true
echo "=== [WIN_CSTUB_PAR MSVC] CAS obj/ ==="
ls -lh "$MSVC_CS_CAS/obj" 2>/dev/null || true
echo "=== [WIN_CSTUB_PAR MSVC] CAS bin/ ==="
ls -lh "$MSVC_CS_CAS/bin" 2>/dev/null || true
if [ "$MSVC_RC" -ne 0 ]; then
  echo "FAIL: WIN_CSTUB_PAR MSVC runner exited with rc=$MSVC_RC" >&2
  cat "$TMP_DIR/win_msvc_cstub_test.out" >&2 2>/dev/null || true
  exit 1
fi
MSVC_OUT1="$("$TMP_DIR/win_msvc_cstub_1.exe" | tr -d '\r')"
[ "$MSVC_OUT1" = "msvc_cstub=936" ] || { echo "FAIL: WIN_CSTUB_PAR MSVC output mismatch: '$MSVC_OUT1'" >&2; exit 1; }
MSVC_OUT2="$("$TMP_DIR/win_msvc_cstub_2.exe" | tr -d '\r')"
[ "$MSVC_OUT2" = "msvc_cstub=936" ] || { echo "FAIL: WIN_CSTUB_PAR MSVC warm output mismatch: '$MSVC_OUT2'" >&2; exit 1; }
MSVC_OUT3="$("$TMP_DIR/win_msvc_cstub_3.exe" | tr -d '\r')"
[ "$MSVC_OUT3" = "msvc_cstub=936" ] || { echo "FAIL: WIN_CSTUB_PAR MSVC custom-LIB output mismatch: '$MSVC_OUT3'" >&2; exit 1; }
MSVC_OUT4="$("$TMP_DIR/win_msvc_cstub_4.exe" | tr -d '\r')"
[ "$MSVC_OUT4" = "msvc_cstub=936" ] || { echo "FAIL: WIN_CSTUB_PAR MSVC _LINK_-env output mismatch: '$MSVC_OUT4'" >&2; exit 1; }
MSVC_OUT5="$("$TMP_DIR/win_msvc_cstub_5.exe" | tr -d '\r')"
[ "$MSVC_OUT5" = "msvc_cstub=936" ] || { echo "FAIL: WIN_CSTUB_PAR MSVC switched-LIB output mismatch: '$MSVC_OUT5'" >&2; exit 1; }
MSVC_OUT6="$("$TMP_DIR/win_msvc_plain_rel.exe" | tr -d '\r')"
[ "$MSVC_OUT6" = "msvc_plain=99" ] || { echo "FAIL: WIN_CSTUB_PAR MSVC --release default-optimized c_sources output mismatch: '$MSVC_OUT6'" >&2; exit 1; }
for _tr in "$TMP_DIR/win_msvc_cstub_1.trace" "$TMP_DIR/win_msvc_cstub_2.trace" "$TMP_DIR/win_msvc_cstub_test.trace"; do
  if grep -q "(local:" "$_tr"; then
    echo "FAIL: WIN_CSTUB_PAR MSVC fell back to local in $_tr" >&2
    exit 1
  fi
done
MSVC_OBJS_1="$(find "$MSVC_CS_CAS/obj" -maxdepth 1 -name 'cstub_*.o' | wc -l | tr -d ' ')"
if [ "$MSVC_OBJS_1" != "5" ]; then
  echo "FAIL: WIN_CSTUB_PAR MSVC expected 5 cstub_*.o, got $MSVC_OBJS_1" >&2
  exit 1
fi
MSVC_HITS_2="$(grep -c '\[cas\] cstub=.* HIT ' "$TMP_DIR/win_msvc_cstub_2.trace" || true)"
if [ "$MSVC_HITS_2" != "5" ] || grep -q '\[cas\] cstub=.* MISS ' "$TMP_DIR/win_msvc_cstub_2.trace"; then
  echo "FAIL: WIN_CSTUB_PAR MSVC warm build expected 5 HIT and 0 MISS (got hits=$MSVC_HITS_2)" >&2
  exit 1
fi
MSVC_HITS_T="$(grep -c '\[cas\] cstub=.* HIT ' "$TMP_DIR/win_msvc_cstub_test.trace" || true)"
if [ "$MSVC_HITS_T" != "5" ] || grep -q '\[cas\] cstub=.* MISS ' "$TMP_DIR/win_msvc_cstub_test.trace"; then
  echo "FAIL: WIN_CSTUB_PAR MSVC warm test expected 5 HIT and 0 MISS (got hits=$MSVC_HITS_T)" >&2
  exit 1
fi
grep -q '\[cas\] bin=msvc_app MISS' "$TMP_DIR/win_msvc_cstub_1.trace" || { echo "FAIL: WIN_CSTUB_PAR MSVC cold build missing '[cas] bin=msvc_app MISS'" >&2; exit 1; }
grep -q '\[cas\] bin=msvc_app HIT' "$TMP_DIR/win_msvc_cstub_2.trace" || { echo "FAIL: WIN_CSTUB_PAR MSVC warm build missing '[cas] bin=msvc_app HIT'" >&2; exit 1; }
if grep -q '\[cas\] bin=msvc_app HIT' "$TMP_DIR/win_msvc_cstub_3.trace" || grep -q '\[cas\] bin=msvc_app MISS' "$TMP_DIR/win_msvc_cstub_3.trace"; then
  echo "FAIL: WIN_CSTUB_PAR MSVC custom LIB must bypass nativebin CAS!" >&2
  exit 1
fi
if grep -q '\[cas\] bin=msvc_app HIT' "$TMP_DIR/win_msvc_cstub_4.trace" || grep -q '\[cas\] bin=msvc_app MISS' "$TMP_DIR/win_msvc_cstub_4.trace"; then
  echo "FAIL: WIN_CSTUB_PAR MSVC _LINK_ env must bypass nativebin CAS!" >&2
  exit 1
fi
grep -q '\[cas\] bin=msvc_app MISS' "$TMP_DIR/win_msvc_cstub_5.trace" || { echo "FAIL: WIN_CSTUB_PAR MSVC switched whitelisted LIB must MISS nativebin CAS!" >&2; exit 1; }
MSVC_BINS_ALL="$(find "$MSVC_CS_CAS/bin" -maxdepth 1 -name 'msvc_app_*.exe' | wc -l | tr -d ' ')"
if [ "$MSVC_BINS_ALL" != "2" ]; then
  echo "FAIL: WIN_CSTUB_PAR MSVC expected 2 msvc_app_*.exe in CAS bin/ (orig LIB + switched LIB), got $MSVC_BINS_ALL" >&2
  exit 1
fi
echo "[PASS] Windows parallel cstub + nativebin CAS (LLVM clang/clang++ MSVC: cold MISS -> warm HIT -> warm test HIT + custom LIB/_LINK_ fail-closed + winlib switch MISS)"

# Every std package's Windows C glue (std/*/csrc/*_win.c, by wildcard so new
# packages are covered) must also compile for the MSVC ABI with zero
# warnings; the std e2e runs above link MinGW. Compile only, no link.
# -D_CRT_SECURE_NO_WARNINGS: the same policy as pionc's own MSVC runtime
# build (compiler/src/cli/main.pion): the CRT's "use the _s variant"
# deprecations of ISO C functions (fopen, getenv) are not defects.
# Each file also gets the relative `-I<dir>` entries of its package's
# `pion.toml` `cc_flags` (resolved against the package directory, as pionc
# does), e.g. std/ioerr/csrc for the header-only `pion_ioerr.h`.
CSRC_START=$(date +%s%N 2>/dev/null || echo 0)
CSRC_BAT="$TMP_DIR/run_msvc_csrc.bat"
CSRC_N=0
printf '@echo off\r\ncall "%s" >nul || exit /b 1\r\n' "$MSVC_ENV_BAT_WIN" > "$CSRC_BAT"
for _src in "$ROOT_DIR"/std/*/csrc/*_win.c; do
  [ -f "$_src" ] || continue
  CSRC_N=$((CSRC_N + 1))
  _pkg="${_src%/csrc/*}"
  _inc=""
  for _f in $(grep -o '"-I[^"]*"' "$_pkg/pion.toml" 2>/dev/null | tr -d '"'); do
    _d="${_f#-I}"
    case "$_d" in /*) ;; *) _d="$_pkg/$_d" ;; esac
    _inc="$_inc -I \"$(cygpath -w "$_d")\""
  done
  printf 'echo [MSVC_CSRC] %s\r\n"%s\\clang.exe" --target=x86_64-pc-windows-msvc -std=c11 -Wall -Wextra -Werror -D_CRT_SECURE_NO_WARNINGS%s -c "%s" -o "%s" || exit /b 1\r\n' \
    "${_src#"$ROOT_DIR"/}" "$LLVM_BIN_WIN" "$_inc" "$(cygpath -w "$_src")" "$(cygpath -w "$TMP_DIR/msvc_csrc_$CSRC_N.obj")" >> "$CSRC_BAT"
done
if [ "$CSRC_N" -eq 0 ]; then
  echo "FAIL: no std/*/csrc/*_win.c found for the MSVC compile check" >&2
  exit 1
fi
MSYS_NO_PATHCONV=1 cmd.exe /c "$(cygpath -w "$CSRC_BAT")" || {
  echo "FAIL: std C glue does not compile cleanly for the MSVC ABI (see the last [MSVC_CSRC] file above)" >&2
  exit 1
}
CSRC_END=$(date +%s%N 2>/dev/null || echo 0)
echo "[PASS] std/*/csrc/*_win.c MSVC ABI compile (x86_64-pc-windows-msvc, -Wall -Wextra -Werror): $CSRC_N files in $(( (CSRC_END - CSRC_START) / 1000000 )) ms"
MSVCEOF

bg_task msvc_cstub "WIN_CSTUB_PAR MSVC" sh -eu "$TMP_DIR/run_msvc_cstub_job.sh" "$TMP_DIR" "$ROOT_DIR" "$PIONC" "$PION_QBE"
if command -v python3 >/dev/null 2>&1; then
  # Shards 2/4 and 3/4 are POSIX-only (IS_WIN=0). Launch the heavy workspace
  # shard (1/4) in Wave 1 alongside WIN_CSTUB_PAR MSVC; shard 0/4 starts in Wave 2.
  bg_task p144_1 "tests/e2e/p144_unit_chunk_action_cache/run_e2e.sh [1/4]" env PION_SHARD=1/4 sh "$ROOT_DIR/tests/e2e/p144_unit_chunk_action_cache/run_e2e.sh" "$PIONC"
fi

seg_mark "[5/5] start the background steps"
# Every std/<pkg> except those scripts/std-pkgs.sh excludes on Windows (std/net;
# std/proc and std/dial run in the background steps below; std/cmdtest and
# std/fetch hold pure tests only, run on macOS and Linux).
# Stress knobs (std/proc's child_communicate loop among them): scripts/e2e-stress-env.sh.
. "$ROOT_DIR/scripts/e2e-stress-env.sh"
pion_e2e_stress_env
# One stderr line per std/proc child_communicate test with its wall time: this
# job's 3-minute budget is watched, and these cmd.exe cases are its slow ones.
PION_PROC_TEST_TIMING=1; export PION_PROC_TEST_TIMING
# std/proc's unit tests mostly wait on cmd.exe children (timeouts, deadlines,
# process trees), not on the CPU: a background step beside the other packages'.
# Margin: on the std-proc pull request that added it (stress knobs on) it ran
# +14.7 s .. +71.5 s and ended 12 s before the last background step was
# joined (+83.8 s). Its slowest case is the CPU-bound cmd.exe echo flood of
# "child_communicate C layer: huge max_bytes, and a busy stream does not
# starve a finished one" (1.0 s alone in the foreground, 14.1 s here while it
# shares the CPUs with the other packages' tests): watch it in
# `[BG_TIME] std/proc unit tests` and the PION_PROC_TEST_TIMING lines.
bg_task proc_unit "std/proc unit tests" sh -euc '
  _rc=0
  J="$("$1" test --json "$2/std/proc")" || _rc=$?
  echo "pionc_win test --json std/proc -> $J"
  [ "$_rc" -eq 0 ] || exit "$_rc"
  printf "%s" "$J" | grep -q "\"ok\":true"
  printf "%s" "$J" | grep -q "\"failed\":0"
' sh "$PIONC" "$ROOT_DIR"
# std/dial's unit tests wait on the network stack, not the CPU: Windows
# retries a refused loopback connect for about 2 s (two of them here), plus
# the fallback delays and deadlines of the Happy Eyeballs cases. Beside the
# other packages' instead of on the foreground path (9.7 s there on the
# 107 s run of ed295f4).
bg_task dial_unit "std/dial unit tests" sh -euc '
  _rc=0
  J="$("$1" test --json "$2/std/dial")" || _rc=$?
  echo "pionc_win test --json std/dial -> $J"
  [ "$_rc" -eq 0 ] || exit "$_rc"
  printf "%s" "$J" | grep -q "\"ok\":true"
  printf "%s" "$J" | grep -q "\"failed\":0"
' sh "$PIONC" "$ROOT_DIR"
# Share the test worker pool across roots, keeping the CLI order in the report.
run_std_units() {
  _unit_roots=
  for TPKG in examples/text_stats $STD_UNIT; do
    set -- "$@" "$ROOT_DIR/$TPKG"
    _unit_roots="$_unit_roots $TPKG"
  done
  _unit_rc=0
  # --events disables build/run overlap and reports progress only after the build.
  printf 'Starting unit tests:%s\n' "$_unit_roots" >&2
  PKG_JSON=$("$PIONC" test --json --events "$TMP_DIR/std_units.events" "$@") || _unit_rc=$?
  printf 'pionc_win test --json%s -> %s\n' "$_unit_roots" "$PKG_JSON"
  [ "$_unit_rc" -eq 0 ] || return "$_unit_rc"
  printf '%s' "$PKG_JSON" | python3 -c '
import json, sys
from itertools import groupby

report = json.load(sys.stdin.buffer)
expected = [root.rsplit("/", 1)[-1] for root in sys.argv[1].split()]
tests = report["tests"]
if (report["ok"] is not True or type(tests) is not list
        or any(type(report[k]) is not int for k in ("failed", "passed", "total"))
        or report["failed"] != 0 or report["passed"] != len(tests) or report["total"] != len(tests)
        or any(t["ok"] is not True or not isinstance(t["name"], str) for t in tests)):
    sys.exit("FAIL: inconsistent or failed unit tests")
groups = [pkg for pkg, _ in groupby(t["pkg"] for t in tests)]
if report["packages"] != expected or groups != expected:
    sys.exit("FAIL: unexpected unit test packages or order")
' "$_unit_roots"
}
run_std_units

seg_mark "[5/5] std unit tests"
# Launch p144 [0/4] and the pionc CLI checks once the std unit tests are done
# (WIN_CSTUB_PAR MSVC and p144 [1/4] already started in Wave 1).
if command -v python3 >/dev/null 2>&1; then
  bg_task p144_0 "tests/e2e/p144_unit_chunk_action_cache/run_e2e.sh [0/4]" env PION_SHARD=0/4 sh "$ROOT_DIR/tests/e2e/p144_unit_chunk_action_cache/run_e2e.sh" "$PIONC"
fi
# The pionc CLI checks below are independent of the foreground (each works in
# its own temporary directory) and run next to it in two background steps:
# test-setup-pion-ci.sh alone (22-27 s) and the five short checks one after
# another (15-24 s). Chained as one step they took 35-52 s and were the last
# step joined on 2 of 3 runs of 12-10.
PIONC_W="$(cygpath -w "$PIONC")"
bg_task setup_pion_rest "scripts/test-setup-pion-ci.sh (non-toolchain cases)" \
  env PION_SETUP_TEST_SKIP=toolchain PION_TEST_REAL_PIONC="$PIONC_W" sh "$ROOT_DIR/scripts/test-setup-pion-ci.sh"
bg_task cli_checks "pionc CLI checks (CAS GC/quota, cache pack-ci, diag wasm-size, docs, diag compile)" \
  env PIONC_W="$PIONC_W" ROOT_DIR="$ROOT_DIR" sh -eu -c '
    t() { T0=$(date +%s); "$@"; echo "[SUB_TIME] $(basename -- "$(dirname -- "$2")")/$(basename -- "$2"): $(( $(date +%s) - T0 ))s"; }
    t python3 "$ROOT_DIR/tests/e2e/cas_orphan_gc_and_quota/run_windows_e2e.py" "$PIONC_W"
    t python3 "$ROOT_DIR/tests/e2e/cache_pack_ci_and_key/run_e2e.py" "$PIONC_W"
    t python3 "$ROOT_DIR/tests/e2e/diag_wasm_size/check.py" "$PIONC_W"
    t python3 "$ROOT_DIR/tests/e2e/pionc_docs/check.py" "$PIONC_W"
    t python3 "$ROOT_DIR/tests/e2e/diag_compile/check.py" "$PIONC_W"
  '
seg_mark "[5/5] start p144 [0/4] + CLI checks"
P27A_OUT="$("$PIONC" run "$ROOT_DIR/tests/e2e/p27a_ergonomics_bug4.pion" | tr -d '\r')"
echo "pionc_win run p27a_ergonomics_bug4 -> $P27A_OUT"
if [ "$P27A_OUT" != "p27a_ergonomics_bug4 ok" ]; then
  echo "FAIL: p27a_ergonomics_bug4 output mismatch: '$P27A_OUT'" >&2
  exit 1
fi

sh "$ROOT_DIR/tests/e2e/p27c2_float_uint_fixedarray/run_e2e.sh" "$PIONC"

seg_mark "[5/5] p27a + p27c2"
# Windows directory junction collision regression for --emit-web-rt
JUNC_BASE="$TMP_DIR/junc_web_rt"
JUNC_REAL="$JUNC_BASE/real"
JUNC_LINK="$JUNC_BASE/junc"
mkdir -p "$JUNC_REAL"
printf 'pub fn main() -> Int { 0 }\n' > "$JUNC_BASE/main.pion"
printf 'SENTINEL_WIN_MJS\n' > "$JUNC_REAL/out.mjs"
if command -v cygpath >/dev/null 2>&1; then
  JUNC_REAL_WIN="$(cygpath -w "$JUNC_REAL")"
  JUNC_LINK_WIN="$(cygpath -w "$JUNC_LINK")"
else
  JUNC_REAL_WIN="$(python3 -c 'import os, sys; print(os.path.abspath(sys.argv[1]))' "$JUNC_REAL")"
  JUNC_LINK_WIN="$(python3 -c 'import os, sys; print(os.path.abspath(sys.argv[1]))' "$JUNC_LINK")"
fi
MSYS_NO_PATHCONV=1 cmd /c mklink /J "$JUNC_LINK_WIN" "$JUNC_REAL_WIN" >/dev/null
JUNC_ERR="$TMP_DIR/junc_err.txt"
if "$PIONC" build --target wasm32 -o "$JUNC_LINK_WIN\\out.mjs" --emit-web-rt="$JUNC_REAL_WIN\\out.mjs" "$JUNC_BASE/main.pion" 2>"$JUNC_ERR"; then
  echo "FAIL: Windows junction existing-file collision should fail" >&2
  MSYS_NO_PATHCONV=1 cmd /c rmdir "$JUNC_LINK_WIN" >/dev/null 2>&1 || true
  exit 1
fi
grep -qi 'collides' "$JUNC_ERR" || { echo "FAIL: Windows junction existing-file error missing 'collides': $(cat "$JUNC_ERR")" >&2; MSYS_NO_PATHCONV=1 cmd /c rmdir "$JUNC_LINK_WIN" >/dev/null 2>&1 || true; exit 1; }
if [ "$(cat "$JUNC_REAL/out.mjs" | tr -d '\r')" != "SENTINEL_WIN_MJS" ]; then
  echo "FAIL: Windows junction collision overwrote real/out.mjs" >&2
  MSYS_NO_PATHCONV=1 cmd /c rmdir "$JUNC_LINK_WIN" >/dev/null 2>&1 || true
  exit 1
fi
if "$PIONC" build --target wasm32 -o "$JUNC_LINK_WIN\\new.mjs" --emit-web-rt="$JUNC_REAL_WIN\\new.mjs" "$JUNC_BASE/main.pion" 2>"$JUNC_ERR"; then
  echo "FAIL: Windows junction non-existent-file collision should fail" >&2
  MSYS_NO_PATHCONV=1 cmd /c rmdir "$JUNC_LINK_WIN" >/dev/null 2>&1 || true
  exit 1
fi
grep -qi 'collides' "$JUNC_ERR" || { echo "FAIL: Windows junction non-existent-file error missing 'collides': $(cat "$JUNC_ERR")" >&2; MSYS_NO_PATHCONV=1 cmd /c rmdir "$JUNC_LINK_WIN" >/dev/null 2>&1 || true; exit 1; }
if [ -e "$JUNC_REAL/new.mjs" ]; then
  echo "FAIL: Windows junction collision created real/new.mjs" >&2
  MSYS_NO_PATHCONV=1 cmd /c rmdir "$JUNC_LINK_WIN" >/dev/null 2>&1 || true
  exit 1
fi

# Relative path (out.mjs vs C:\...\out.mjs) and drive-root path (\...\out.mjs vs C:\...\out.mjs) collisions
if (cd "$JUNC_REAL" && "$PIONC" build --target wasm32 -o "out.mjs" --emit-web-rt="$JUNC_REAL_WIN\\out.mjs" "$JUNC_BASE/main.pion" 2>"$JUNC_ERR"); then
  echo "FAIL: Windows relative-vs-abs collision should fail" >&2
  MSYS_NO_PATHCONV=1 cmd /c rmdir "$JUNC_LINK_WIN" >/dev/null 2>&1 || true
  exit 1
fi
grep -qi 'collides' "$JUNC_ERR" || { echo "FAIL: Windows relative-vs-abs error missing 'collides': $(cat "$JUNC_ERR")" >&2; MSYS_NO_PATHCONV=1 cmd /c rmdir "$JUNC_LINK_WIN" >/dev/null 2>&1 || true; exit 1; }
if [ "$(cat "$JUNC_REAL/out.mjs" | tr -d '\r')" != "SENTINEL_WIN_MJS" ]; then
  echo "FAIL: Windows relative-vs-abs collision overwrote real/out.mjs" >&2
  MSYS_NO_PATHCONV=1 cmd /c rmdir "$JUNC_LINK_WIN" >/dev/null 2>&1 || true
  exit 1
fi
JUNC_DRV_ROOT_WIN="${JUNC_REAL_WIN#?:}"
if (cd "$JUNC_REAL" && MSYS_NO_PATHCONV=1 "$PIONC" build --target wasm32 -o "${JUNC_DRV_ROOT_WIN}\\new.mjs" --emit-web-rt="$JUNC_REAL_WIN\\new.mjs" "$JUNC_BASE/main.pion" 2>"$JUNC_ERR"); then
  echo "FAIL: Windows drive-root-vs-abs collision should fail" >&2
  MSYS_NO_PATHCONV=1 cmd /c rmdir "$JUNC_LINK_WIN" >/dev/null 2>&1 || true
  exit 1
fi
grep -qi 'collides' "$JUNC_ERR" || { echo "FAIL: Windows drive-root-vs-abs error missing 'collides': $(cat "$JUNC_ERR")" >&2; MSYS_NO_PATHCONV=1 cmd /c rmdir "$JUNC_LINK_WIN" >/dev/null 2>&1 || true; exit 1; }
if [ -e "$JUNC_REAL/new.mjs" ]; then
  echo "FAIL: Windows drive-root-vs-abs collision created real/new.mjs" >&2
  MSYS_NO_PATHCONV=1 cmd /c rmdir "$JUNC_LINK_WIN" >/dev/null 2>&1 || true
  exit 1
fi
MSYS_NO_PATHCONV=1 cmd /c rmdir "$JUNC_LINK_WIN" >/dev/null 2>&1 || true
echo "[PASS] Windows directory junction, relative & drive-root --emit-web-rt collision guards verified"
seg_mark "[5/5] junction collision guards"

# Lightweight Windows parallel workspace build smoke test (exercises CreateProcessW / WaitForMultipleObjects)
WIN_PAR_WS="$TMP_DIR/win_par_ws"
mkdir -p "$WIN_PAR_WS/lib_a/src" "$WIN_PAR_WS/lib_b/src" "$WIN_PAR_WS/app/src"
cat <<'EOF' > "$WIN_PAR_WS/lib_a/pion.toml"
[package]
name = "lib_a"
version = "0.1.0"
EOF
cat <<'EOF' > "$WIN_PAR_WS/lib_a/src/lib.pion"
pub fn val_a() -> Int { 19 }
EOF
cat <<'EOF' > "$WIN_PAR_WS/lib_b/pion.toml"
[package]
name = "lib_b"
version = "0.1.0"
EOF
cat <<'EOF' > "$WIN_PAR_WS/lib_b/src/lib.pion"
pub fn val_b() -> Int { 23 }
EOF
cat <<'EOF' > "$WIN_PAR_WS/app/pion.toml"
[package]
name = "win_par_app"
version = "0.1.0"

[dependencies]
lib_a = { path = "../lib_a" }
lib_b = { path = "../lib_b" }
EOF
cat <<'EOF' > "$WIN_PAR_WS/app/src/main.pion"
import "lib_a"
import "lib_b"

pub fn main(w : World) -> Int {
  let v = lib_a::val_a() + lib_b::val_b()
  io_println(w, "winpar=" + v.to_string())
  0
}
EOF
mkdir -p "$TMP_DIR/cas_winpar_1" "$TMP_DIR/cas_winpar_4"
PION_WS_PAR_MIN_PKG_BYTES=1 PION_CACHE_DIR="$TMP_DIR/cas_winpar_1" "$PIONC" build --jobs 1 -o "$TMP_DIR/winpar_j1.exe" "$WIN_PAR_WS/app"
PION_WS_PAR_MIN_PKG_BYTES=1 PION_CACHE_DIR="$TMP_DIR/cas_winpar_4" "$PIONC" build --jobs 4 -o "$TMP_DIR/winpar_j4.exe" "$WIN_PAR_WS/app"
WINPAR_OUT1="$("$TMP_DIR/winpar_j1.exe" | tr -d '\r')"
WINPAR_OUT4="$("$TMP_DIR/winpar_j4.exe" | tr -d '\r')"
if [ "$WINPAR_OUT1" != "winpar=42" ] || [ "$WINPAR_OUT4" != "winpar=42" ]; then
  echo "FAIL: Windows parallel workspace smoke mismatch: j1='$WINPAR_OUT1' j4='$WINPAR_OUT4'" >&2
  exit 1
fi
echo "[PASS] Windows multi-package parallel build smoke (--jobs 1 vs --jobs 4)"
seg_mark "[5/5] multi-package parallel build"

# Lightweight Windows cstub CAS (cold -> warm HIT with 0 obj/ bloat -> header edit MISS) + extern "C" fn value smoke (< 3s)
WIN_CSTUB_WS="$TMP_DIR/win_cstub_ws"
WIN_CSTUB_CAS="$TMP_DIR/cas_win_cstub"
mkdir -p "$WIN_CSTUB_WS/pkg/src" "$WIN_CSTUB_WS/pkg/csrc" "$WIN_CSTUB_CAS"
cat <<'EOF' > "$WIN_CSTUB_WS/pkg/csrc/win_hdr.h"
#define WIN_CSTUB_BASE 100
EOF
cat <<'EOF' > "$WIN_CSTUB_WS/pkg/csrc/win_stub.c"
#include <stdint.h>
#include "win_hdr.h"
static int32_t g_win_acc = 0;
int32_t win_cstub_base(void) { return WIN_CSTUB_BASE; }
int32_t win_add_i32(int32_t a, int32_t b) { return a + b; }
void win_bump_void(int32_t d) { g_win_acc += d; }
int32_t win_get_acc(void) { return g_win_acc; }
double win_half_f64(double x) { return x * 0.5; }
EOF
cat <<'EOF' > "$WIN_CSTUB_WS/pkg/pion.toml"
[package]
name = "win_cstub_pkg"
version = "0.1.0"

[link]
c_sources = ["csrc/win_stub.c"]
EOF
cat <<'EOF' > "$WIN_CSTUB_WS/pkg/src/main.pion"
extern "C" fn win_cstub_base() -> Int = "win_cstub_base"
extern "C" fn win_add_i32(a : Int, b : Int) -> Int = "win_add_i32"
extern "C" fn win_bump_void(d : Int) -> Unit = "win_bump_void"
extern "C" fn win_get_acc() -> Int = "win_get_acc"
extern "C" fn win_half_f64(x : Double) -> Double = "win_half_f64"

fn apply2(f : (Int, Int) -> Int, a : Int, b : Int) -> Int { f(a, b) }
fn apply_v(f : (Int) -> Unit, d : Int) -> Unit { f(d) }

pub fn main(w : World) -> Int {
  let f_add : (Int, Int) -> Int = win_add_i32
  let f_half : (Double) -> Double = win_half_f64
  apply_v(win_bump_void, 7)
  let sum = apply2(f_add, win_cstub_base(), win_get_acc())
  let h = f_half(10.0)
  io_println(w, "win_cstub=" + sum.to_string() + ",half=" + h.to_int().to_string())
  0
}
EOF
PION_CAS_TRACE=1 PION_CACHE_DIR="$WIN_CSTUB_CAS" "$PIONC" build -o "$TMP_DIR/win_cstub_1.exe" "$WIN_CSTUB_WS/pkg" 2>"$TMP_DIR/win_cstub_1.trace"
WIN_CSTUB_OUT1="$("$TMP_DIR/win_cstub_1.exe" | tr -d '\r')"
[ "$WIN_CSTUB_OUT1" = "win_cstub=107,half=5" ] || { echo "FAIL: Windows cstub cold output mismatch: '$WIN_CSTUB_OUT1'" >&2; exit 1; }
if grep -q "(local:" "$TMP_DIR/win_cstub_1.trace"; then
  echo "FAIL: Windows cstub cold build fell back to local:" >&2
  cat "$TMP_DIR/win_cstub_1.trace" >&2
  exit 1
fi
WIN_CSTUB_OBJS_1="$(find "$WIN_CSTUB_CAS/obj" -maxdepth 1 -name 'cstub_*.o' | wc -l | tr -d ' ')"
[ "$WIN_CSTUB_OBJS_1" = "1" ] || { echo "FAIL: Windows cstub cold expected 1 cstub_*.o, got $WIN_CSTUB_OBJS_1" >&2; exit 1; }

PION_CAS_TRACE=1 PION_CACHE_DIR="$WIN_CSTUB_CAS" "$PIONC" build -o "$TMP_DIR/win_cstub_2.exe" "$WIN_CSTUB_WS/pkg" 2>"$TMP_DIR/win_cstub_2.trace"
grep -q "cstub=.*win_stub\.c HIT key=" "$TMP_DIR/win_cstub_2.trace" || { echo "FAIL: Windows cstub warm build did not HIT:" >&2; cat "$TMP_DIR/win_cstub_2.trace" >&2; exit 1; }
WIN_CSTUB_OBJS_2="$(find "$WIN_CSTUB_CAS/obj" -maxdepth 1 -name 'cstub_*.o' | wc -l | tr -d ' ')"
[ "$WIN_CSTUB_OBJS_2" = "1" ] || { echo "FAIL: Windows cstub warm build bloated obj/ ($WIN_CSTUB_OBJS_1 -> $WIN_CSTUB_OBJS_2)" >&2; exit 1; }

cat <<'EOF' > "$WIN_CSTUB_WS/pkg/csrc/win_hdr.h"
#define WIN_CSTUB_BASE 200
EOF
PION_CAS_TRACE=1 PION_CACHE_DIR="$WIN_CSTUB_CAS" "$PIONC" build -o "$TMP_DIR/win_cstub_3.exe" "$WIN_CSTUB_WS/pkg" 2>"$TMP_DIR/win_cstub_3.trace"
grep -q "cstub=.*win_stub\.c MISS key=" "$TMP_DIR/win_cstub_3.trace" || { echo "FAIL: Windows cstub header-edit build did not MISS:" >&2; cat "$TMP_DIR/win_cstub_3.trace" >&2; exit 1; }
WIN_CSTUB_OUT3="$("$TMP_DIR/win_cstub_3.exe" | tr -d '\r')"
[ "$WIN_CSTUB_OUT3" = "win_cstub=207,half=5" ] || { echo "FAIL: Windows cstub header-edit output mismatch: '$WIN_CSTUB_OUT3'" >&2; exit 1; }
echo "[PASS] Windows cstub CAS (cold -> warm HIT -> header edit MISS) + extern \"C\" fn value smoke"
seg_mark "[5/5] cstub CAS"

# V1 benchmark checksums (`run --release`, timings printed for reference only):
# launched here so it overlaps parallel cstub CAS (MinGW), locked git dependency,
# and the tail of the other background steps (joined by bg_task_join_all below).
bg_task bench "V1 benchmark checksums" env PIONC="$PIONC" ROOT_DIR="$ROOT_DIR" sh -eu -c '
  ms() {
    _t="$(date +%s%N 2>/dev/null || true)"
    case "$_t" in
      "" | *[!0-9]*) python3 -c "import time; print(int(time.time()*1000))" ;;
      *) echo $((_t / 1000000)) ;;
    esac
  }
  verify_bench() {
    name="$1"
    expected="$2"
    shift 2
    tb0=$(ms)
    got="$("$PIONC" run --release "$ROOT_DIR/benchmarks/pion/${name}.pion" "$@" | tr -d "\r")"
    tb1=$(ms)
    echo "WINDOWS_X64 ${name}: $((tb1 - tb0))ms out='"'"'${got}'"'"'"
    if [ "$got" != "$expected" ]; then
      echo "FAIL: ${name} checksum mismatch! expected='"'"'${expected}'"'"' got='"'"'${got}'"'"'" >&2
      exit 1
    fi
  }
  verify_bench nbody "-0.169075164 -0.169083134"
  verify_bench binarytrees "stretch=262143 long=131071 total=14592688"
  verify_bench fannkuchredux "73196 38"
  verify_bench mandelbrot_mt "6351041 721219984" -- 4
  verify_bench hashmap_str "200000 208681440 205599 815496841"
'

# Multi-file parallel (--jobs 2) Windows cstub CAS E2E (< 15s):
#   1) MSYS2 gcc/g++: par_lib (2 .c + 2 .cpp + par_hdr.h) + par_app (1 .c + test)
#   2) LLVM clang.exe/clang++.exe + VS2022 MSVC (when installed, e.g. GitHub Actions windows-latest)
WIN_CSTUB_PAR_WS="$TMP_DIR/win_cstub_par_ws"
WIN_CSTUB_PAR_CAS="$TMP_DIR/cas_win_cstub_par"
mkdir -p "$WIN_CSTUB_PAR_WS/par_lib/src" "$WIN_CSTUB_PAR_WS/par_lib/csrc" \
         "$WIN_CSTUB_PAR_WS/par_app/src" "$WIN_CSTUB_PAR_WS/par_app/csrc" \
         "$WIN_CSTUB_PAR_CAS"
cat <<'EOF' > "$WIN_CSTUB_PAR_WS/par_lib/csrc/par_hdr.h"
#define PAR_BASE 100
EOF
cat <<'EOF' > "$WIN_CSTUB_PAR_WS/par_lib/csrc/c1.c"
#include <stdint.h>
#include "par_hdr.h"
int32_t par_c1(void) { return PAR_BASE + 1; }
EOF
cat <<'EOF' > "$WIN_CSTUB_PAR_WS/par_lib/csrc/c2.c"
#include <stdint.h>
#include "par_hdr.h"
int32_t par_c2(void) { return PAR_BASE + 2; }
EOF
cat <<'EOF' > "$WIN_CSTUB_PAR_WS/par_lib/csrc/p1.cpp"
#include <cstdint>
#include "par_hdr.h"
extern "C" int32_t par_p1(void) { return PAR_BASE + 3; }
EOF
cat <<'EOF' > "$WIN_CSTUB_PAR_WS/par_lib/csrc/p2.cpp"
#include <cstdint>
#include "par_hdr.h"
extern "C" int32_t par_p2(void) { return PAR_BASE + 4; }
EOF
cat <<'EOF' > "$WIN_CSTUB_PAR_WS/par_lib/pion.toml"
[package]
name = "par_lib"
version = "0.1.0"

[link]
c_sources = ["csrc/c1.c", "csrc/c2.c", "csrc/p1.cpp", "csrc/p2.cpp"]
EOF
cat <<'EOF' > "$WIN_CSTUB_PAR_WS/par_lib/src/lib.pion"
extern "C" fn par_c1() -> Int = "par_c1"
extern "C" fn par_c2() -> Int = "par_c2"
extern "C" fn par_p1() -> Int = "par_p1"
extern "C" fn par_p2() -> Int = "par_p2"

pub fn lib_sum() -> Int {
  par_c1() + par_c2() + par_p1() + par_p2()
}
EOF
cat <<'EOF' > "$WIN_CSTUB_PAR_WS/par_app/csrc/app_c.c"
#include <stdint.h>
int32_t par_app_c(void) { return 12; }
EOF
cat <<'EOF' > "$WIN_CSTUB_PAR_WS/par_app/pion.toml"
[package]
name = "par_app"
version = "0.1.0"

[dependencies]
par_lib = { path = "../par_lib" }

[link]
c_sources = ["csrc/app_c.c"]
EOF
cat <<'EOF' > "$WIN_CSTUB_PAR_WS/par_app/src/main.pion"
import "par_lib"

extern "C" fn par_app_c() -> Int = "par_app_c"

pub fn par_total() -> Int {
  par_lib::lib_sum() + par_app_c()
}

pub fn main(w : World) -> Int {
  io_println(w, "par_cstub=" + par_total().to_string())
  0
}
EOF
cat <<'EOF' > "$WIN_CSTUB_PAR_WS/par_app/src/app_test.pion"
test "par_cstub_ok" {
  debug_assert(par_total() == 422, "par_cstub_ok")
}
EOF

PION_CAS_TRACE=1 PION_CACHE_DIR="$WIN_CSTUB_PAR_CAS" "$PIONC" build --jobs 2 -o "$TMP_DIR/win_cstub_par_1.exe" "$WIN_CSTUB_PAR_WS/par_app" 2>"$TMP_DIR/win_cstub_par_1.trace"
WIN_PAR_CS_OUT1="$("$TMP_DIR/win_cstub_par_1.exe" | tr -d '\r')"
[ "$WIN_PAR_CS_OUT1" = "par_cstub=422" ] || { echo "FAIL: WIN_CSTUB_PAR cold output mismatch: '$WIN_PAR_CS_OUT1'" >&2; cat "$TMP_DIR/win_cstub_par_1.trace" >&2; exit 1; }
if grep -q "(local:" "$TMP_DIR/win_cstub_par_1.trace"; then
  echo "FAIL: WIN_CSTUB_PAR cold build fell back to local:" >&2
  cat "$TMP_DIR/win_cstub_par_1.trace" >&2
  exit 1
fi
WIN_PAR_CS_OBJS_1="$(find "$WIN_CSTUB_PAR_CAS/obj" -maxdepth 1 -name 'cstub_*.o' | wc -l | tr -d ' ')"
if [ "$WIN_PAR_CS_OBJS_1" != "5" ]; then
  echo "FAIL: WIN_CSTUB_PAR cold expected 5 cstub_*.o, got $WIN_PAR_CS_OBJS_1" >&2
  cat "$TMP_DIR/win_cstub_par_1.trace" >&2
  exit 1
fi

PION_CAS_TRACE=1 PION_CACHE_DIR="$WIN_CSTUB_PAR_CAS" "$PIONC" build --jobs 2 -o "$TMP_DIR/win_cstub_par_2.exe" "$WIN_CSTUB_PAR_WS/par_app" 2>"$TMP_DIR/win_cstub_par_2.trace"
WIN_PAR_CS_HITS_2="$(grep -c '\[cas\] cstub=.* HIT ' "$TMP_DIR/win_cstub_par_2.trace" || true)"
if [ "$WIN_PAR_CS_HITS_2" != "5" ] || grep -q '\[cas\] cstub=.* MISS ' "$TMP_DIR/win_cstub_par_2.trace" || grep -q "(local:" "$TMP_DIR/win_cstub_par_2.trace"; then
  echo "FAIL: WIN_CSTUB_PAR warm build expected 5 HIT and 0 MISS/local (got hits=$WIN_PAR_CS_HITS_2):" >&2
  cat "$TMP_DIR/win_cstub_par_2.trace" >&2
  exit 1
fi
WIN_PAR_CS_OBJS_2="$(find "$WIN_CSTUB_PAR_CAS/obj" -maxdepth 1 -name 'cstub_*.o' | wc -l | tr -d ' ')"
if [ "$WIN_PAR_CS_OBJS_2" != "5" ]; then
  echo "FAIL: WIN_CSTUB_PAR warm build bloated obj/ ($WIN_PAR_CS_OBJS_1 -> $WIN_PAR_CS_OBJS_2)" >&2
  cat "$TMP_DIR/win_cstub_par_2.trace" >&2
  exit 1
fi

PION_CAS_TRACE=1 PION_CACHE_DIR="$WIN_CSTUB_PAR_CAS" "$PIONC" test --jobs 2 "$WIN_CSTUB_PAR_WS/par_app" > "$TMP_DIR/win_cstub_par_test.out" 2>"$TMP_DIR/win_cstub_par_test.trace"
WIN_PAR_CS_HITS_T="$(grep -c '\[cas\] cstub=.* HIT ' "$TMP_DIR/win_cstub_par_test.trace" || true)"
if [ "$WIN_PAR_CS_HITS_T" != "5" ] || grep -q '\[cas\] cstub=.* MISS ' "$TMP_DIR/win_cstub_par_test.trace" || grep -q "(local:" "$TMP_DIR/win_cstub_par_test.trace"; then
  echo "FAIL: WIN_CSTUB_PAR warm test expected 5 HIT and 0 MISS/local (got hits=$WIN_PAR_CS_HITS_T):" >&2
  cat "$TMP_DIR/win_cstub_par_test.trace" >&2
  exit 1
fi
echo "[PASS] Windows parallel cstub CAS (MSYS2 --jobs 2: 2 .c + 2 .cpp + app .c, cold -> warm build HIT -> warm test HIT)"
seg_mark "[5/5] parallel cstub CAS (MinGW)"

# Regression for issues #266 and #268: locked git dependency resolution on Windows
# must work WITHOUT MSYS=noglob in the caller environment (direct `git` invocation,
# no MSYS `env.exe` brace-globbing `<rev>^{commit}`), and checkout read-only marking
# must use native file APIs (zero System32 `find.exe` error noise, files genuinely RO).
WIN_GIT_DIR="$TMP_DIR/win_git_dep"
WIN_GIT_REPO="$WIN_GIT_DIR/repo"
WIN_GIT_APP="$WIN_GIT_DIR/app"
WIN_GIT_CAS="$WIN_GIT_DIR/cas"
mkdir -p "$WIN_GIT_REPO/src" "$WIN_GIT_APP/src" "$WIN_GIT_CAS"
cat > "$WIN_GIT_REPO/pion.toml" <<'EOF'
[package]
name = "win_gdep"
version = "0.1.0"
EOF
cat > "$WIN_GIT_REPO/src/lib.pion" <<'EOF'
pub fn answer() -> Int { 77 }
EOF
cat > "$WIN_GIT_REPO/win_gdep_test.pion" <<'EOF'
test "ext_only" { debug_assert(answer() == 77, "ext") }
EOF
WIN_GIT_PATH="$PATH"
if [ -d "/c/Program Files/Git/cmd" ]; then
  WIN_GIT_PATH="/c/Program Files/Git/cmd:$WIN_GIT_PATH"
fi
if [ -d "/c/Program Files/Git/usr/bin" ]; then
  # Put Git for Windows' MSYS usr/bin (with MSYS env.exe) on PATH too so this test
  # proves pionc invokes git directly and never triggers MSYS env.exe globbing.
  WIN_GIT_PATH="$WIN_GIT_PATH:/c/Program Files/Git/usr/bin"
fi
PATH="$WIN_GIT_PATH" git -C "$WIN_GIT_REPO" init -q
PATH="$WIN_GIT_PATH" git -C "$WIN_GIT_REPO" config user.name "Pion CI"
PATH="$WIN_GIT_PATH" git -C "$WIN_GIT_REPO" config user.email "ci@example.com"
PATH="$WIN_GIT_PATH" git -C "$WIN_GIT_REPO" add -A
PATH="$WIN_GIT_PATH" git -C "$WIN_GIT_REPO" commit -q -m "init win_gdep"
WIN_GIT_REV="$(PATH="$WIN_GIT_PATH" git -C "$WIN_GIT_REPO" rev-parse HEAD)"
WIN_GIT_URL="file:///$(cygpath -m "$WIN_GIT_REPO")"
cat > "$WIN_GIT_APP/pion.toml" <<EOF
[package]
name = "win_gapp"
version = "0.1.0"

[dependencies]
win_gdep = { git = "$WIN_GIT_URL", rev = "$WIN_GIT_REV" }
EOF
cat > "$WIN_GIT_APP/src/main.pion" <<'EOF'
import "win_gdep"
pub fn main(world : World) -> Int {
  io_println(world, "wingit=" + win_gdep::answer().to_string())
  0
}
EOF
# Explicitly unset MSYS so any regression back to MSYS env.exe globbing fails here.
env -u MSYS PATH="$WIN_GIT_PATH" PION_CACHE_DIR="$WIN_GIT_CAS" "$PIONC" fetch "$WIN_GIT_APP" >"$TMP_DIR/win_git_fetch.out" 2>"$TMP_DIR/win_git_fetch.err"
if grep -qi "FIND:\|Parameter format" "$TMP_DIR/win_git_fetch.err"; then
  echo "FAIL: Windows git checkout invoked System32 find.exe:" >&2
  cat "$TMP_DIR/win_git_fetch.err" >&2
  exit 1
fi
WIN_CO_FILE="$WIN_GIT_CAS/git/checkouts/$WIN_GIT_REV/src/lib.pion"
if [ ! -f "$WIN_CO_FILE" ]; then
  echo "FAIL: expected checked-out git dependency file $WIN_CO_FILE" >&2
  exit 1
fi
# Verify Windows classifies cached git dependencies as external (`source: "git"`, not `"path"`)
# and `pionc test --no-run --deps` skips the external git dependency.
env -u MSYS PATH="$WIN_GIT_PATH" PION_CACHE_DIR="$WIN_GIT_CAS" "$PIONC" fetch --json "$WIN_GIT_APP" >"$TMP_DIR/win_git_fetch.json"
python3 - "$TMP_DIR/win_git_fetch.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d.get("ok") is True, d
by_name = {p["name"]: p for p in d.get("packages", [])}
assert by_name.get("win_gdep", {}).get("source") == "git", by_name
PY
cat > "$WIN_GIT_APP/win_gapp_test.pion" <<'EOF'
test "win_gapp_ok" { debug_assert(1 + 1 == 2, "ok") }
EOF
env -u MSYS PATH="$WIN_GIT_PATH" PION_CACHE_DIR="$WIN_GIT_CAS" "$PIONC" test --no-run --deps --json "$WIN_GIT_APP" >"$TMP_DIR/win_git_norun.json"
python3 - "$TMP_DIR/win_git_norun.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d.get("ok") is True and d.get("no_run") is True, d
assert "win_gdep" not in d.get("packages", []), d
assert len(d.get("binaries", [])) == 1 and d["binaries"][0]["package"] == "win_gapp", d
PY
rm -f "$WIN_GIT_APP/win_gapp_test.pion"
python3 - "$(cygpath -w "$WIN_CO_FILE")" <<'PY'
import ctypes, sys
p = sys.argv[1]
attrs = ctypes.windll.kernel32.GetFileAttributesW(p)
assert attrs != 0xFFFFFFFF and (attrs & 0x1), f"FAIL: expected FILE_ATTRIBUTE_READONLY on {p}, attrs={hex(attrs)}"
PY
# Build --locked against a BRAND-NEW EMPTY second CAS so we actually exercise the cold
# locked-commit mirror clone + `drv_git_has_commit` + atomic read-only checkout path (#266/#268).
WIN_GIT_CAS2="$WIN_GIT_DIR/cas2"
mkdir -p "$WIN_GIT_CAS2"
env -u MSYS PATH="$WIN_GIT_PATH" PION_CACHE_DIR="$WIN_GIT_CAS2" "$PIONC" build --locked -o "$TMP_DIR/win_gapp.exe" "$WIN_GIT_APP" 2>"$TMP_DIR/win_git_build.err"
if grep -qi "FIND:\|Parameter format" "$TMP_DIR/win_git_build.err"; then
  echo "FAIL: Windows locked git build invoked System32 find.exe:" >&2
  cat "$TMP_DIR/win_git_build.err" >&2
  exit 1
fi
WIN_CO_FILE2="$WIN_GIT_CAS2/git/checkouts/$WIN_GIT_REV/src/lib.pion"
if [ ! -f "$WIN_CO_FILE2" ] || [ -e "$WIN_GIT_CAS2/git/checkouts/$WIN_GIT_REV/.git" ]; then
  echo "FAIL: expected clean read-only checkout in second CAS $WIN_CO_FILE2" >&2
  exit 1
fi
python3 - "$(cygpath -w "$WIN_CO_FILE2")" <<'PY'
import ctypes, sys
p = sys.argv[1]
attrs = ctypes.windll.kernel32.GetFileAttributesW(p)
assert attrs != 0xFFFFFFFF and (attrs & 0x1), f"FAIL: expected FILE_ATTRIBUTE_READONLY on {p}, attrs={hex(attrs)}"
PY
WIN_GIT_OUT="$("$TMP_DIR/win_gapp.exe" | tr -d '\r')"
[ "$WIN_GIT_OUT" = "wingit=77" ] || { echo "FAIL: WIN_GIT_DEP output mismatch: '$WIN_GIT_OUT'" >&2; cat "$TMP_DIR/win_git_build.err" >&2; exit 1; }
# A dangling junction makes GetFinalPathNameByHandle unavailable. Only
# an in-repository missing target can be repaired from the locked commit.
WIN_PART="$WIN_GIT_DIR/partial"
WIN_TREE="$WIN_PART/checkouts/$WIN_GIT_REV"
WIN_MEMBER="$WIN_GIT_DIR/member"
mkdir -p "$WIN_TREE" "$WIN_MEMBER/src"
printf '1\n' > "$WIN_TREE.ro"
sed 's/ }$/, subdir = "alias" }/' "$WIN_GIT_APP/pion.toml" > "$WIN_MEMBER/pion.toml"
cp "$WIN_GIT_APP/src/main.pion" "$WIN_MEMBER/src/"
cat > "$WIN_MEMBER/pion.lock" <<EOF
version = 1

[[package]]
name = "win_gdep"
git = "$WIN_GIT_URL"
ref = "rev:$WIN_GIT_REV"
rev = "$WIN_GIT_REV"
subdir = "alias"
EOF
WIN_ALIAS="$(cygpath -w "$WIN_TREE/alias")"
for target in "$WIN_TREE/missing" "$WIN_PART/outside" "$WIN_TREE/alias"; do
  MSYS_NO_PATHCONV=1 cmd /c mklink /J "$WIN_ALIAS" "$(cygpath -w "$target")" >/dev/null
  if PION_GIT_CACHE_DIR="$(cygpath -m "$WIN_PART")" "$PIONC" fetch --locked --offline "$WIN_MEMBER" >"$TMP_DIR/partial.log" 2>&1; then
    echo "FAIL: accepted dangling checkout junction to $target" >&2
    exit 1
  fi
  MSYS_NO_PATHCONV=1 cmd /c rmdir "$WIN_ALIAS" >/dev/null
  want="cannot resolve path"
  if [ "$target" = "$WIN_TREE/missing" ]; then want="incomplete local git checkout"; fi
  grep -qF "$want" "$TMP_DIR/partial.log" || { cat "$TMP_DIR/partial.log" >&2; exit 1; }
done
echo "[PASS] Windows git checkout junctions (missing, outside, circular)"
echo "[PASS] Windows locked git dependency (cold 2nd CAS) without MSYS=noglob & atomic native read-only checkout"
seg_mark "[5/5] locked git dependency"

FP_ASM_WAS_RUNNING=0
if bg_task_running fp_asm; then FP_ASM_WAS_RUNNING=1; fi
bg_task_join_all
if [ -n "$CPU_SAMPLER_PID" ]; then
  kill "$CPU_SAMPLER_PID" 2>/dev/null || true
  wait "$CPU_SAMPLER_PID" 2>/dev/null || true
  python3 - "$TMP_DIR/cpu_sample.csv" "$CPU_SAMPLE_T0" <<'PYEOF' || true
import csv, sys
rows = [r for r in csv.reader(open(sys.argv[1], errors="replace")) if r]
head, data = rows[0], rows[1:]
cores = [i for i, h in enumerate(head) if "Processor(" in h and "_Total" not in h]
t0 = float(sys.argv[2])
for k, r in enumerate(data):
    try:
        v = [float(r[i]) for i in cores]
    except (ValueError, IndexError):
        continue
    print("[CPU_SAMPLE] +%.0fs busy %s (cores >= 90%%: %d of %d)" % (t0 + 2 * k, " ".join("%3.0f" % x for x in v), sum(x >= 90 for x in v), len(v)))
PYEOF
fi
if [ "$FP_ASM_WAS_RUNNING" = 1 ]; then
  echo "[PASS] Windows x86_64 (amd64_win) Stage ${FP_A} == Stage ${FP_B} ASM BIT-FOR-BIT IDENTICAL"
fi
seg_mark "[5/5] join the background steps (incl. benchmark checksums)"

echo "ALL WINDOWS X86_64 (amd64_win) NATIVE BUILD, SELF-HOST & BENCHMARK CHECKSUM GATES PASSED!"
GATE_ELAPSED_S=$(( ($(now_ms) - T_GATE_START) / 1000 ))
echo "test-windows.sh total duration: ${GATE_ELAPSED_S}s"
if [ "$GATE_ELAPSED_S" -gt 60 ]; then
  if [ "${GITHUB_ACTIONS:-}" = "true" ]; then
    echo "::warning title=CI duration > 60s::test-windows.sh took ${GATE_ELAPSED_S}s (target <= 60s, hard timeout 180s)"
  fi
  echo "[WARN] test-windows.sh took ${GATE_ELAPSED_S}s (> 60s target)"
fi
