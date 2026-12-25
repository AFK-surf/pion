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

usage() {
  echo "usage: test-windows.sh [--bootstrap-only [-- command [args...]] | --e2e-only]" >&2
  exit 2
}

MODE="full"
if [ "$#" -gt 0 ]; then
  case "$1" in
    --bootstrap-only)
      MODE="bootstrap"
      shift
      if [ "$#" -gt 0 ]; then
        [ "$1" = -- ] && [ "$#" -ge 2 ] && [ -n "$2" ] || usage
        shift
      fi
      ;;
    --e2e-only) [ "$#" -eq 1 ] || usage; MODE="e2e"; shift ;;
    *) usage ;;
  esac
fi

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

# Called only after the compiler, runtime and UCRT64 tools are ready.
start_x64_package_tests() {
  for suite in diag_deps pkg_install; do
    # Both suites also create private caches below TMPDIR.
    mkdir -p "$TMP_DIR/cas_$suite"
    bg_task_low "$suite" "tests/e2e/$suite/run_e2e.sh" env CC="$CC" \
      TMPDIR="$TMP_DIR/cas_$suite" PION_CACHE_DIR="$TMP_DIR/cas_$suite" \
      sh "$ROOT_DIR/tests/e2e/$suite/run_e2e.sh" "$PIONC"
  done
}

now_ms() {
  python3 -S -c 'import time; print(int(time.time()*1000))'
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
. "$ROOT_DIR/scripts/need-built.sh"
# The std package lists of [5/5] (scripts/std-pkgs.sh), worked out once here,
# before any background step loads the CPUs: under that load the script's
# MSYS2 process starts cost about 13 s of the critical path (two calls).
if [ "$MODE" != "bootstrap" ]; then
  STD_E2E_REST=$(sh "$ROOT_DIR/scripts/std-pkgs.sh" e2e-windows-rest)
  sh "$ROOT_DIR/scripts/std-pkgs.sh" unit-windows > "$TMP_DIR/std_unit.txt"
  STD_UNIT=$(tr -d '\r' < "$TMP_DIR/std_unit.txt")
  seg_mark "std package lists"
fi
DEADLINE_PID=""
stage_pid=""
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
  if [ -n "${stage_pid:-}" ]; then
    wait "$stage_pid" 2>/dev/null || true
    stage_pid=""
  fi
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
    bg_start "$_job_log" python3 -S -c '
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
  python3 -S - "$_job_pid_file" "$ROOT_DIR/scripts/bg-lib.sh" <<'PYEOF'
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
bg_task qbe_build "QBE build" env CC="$CC" sh "$ROOT_DIR/scripts/build-qbe.sh" "$OUT_DIR/qbe.exe"
SEED_SSA="$TMP_DIR/pionc-seed.ssa"
bg_task seed "unpack seed" sh -euc 'gzip -dc "$1" > "$2"' seed "$ROOT_DIR/bootstrap/pionc-seed.ssa.gz" "$SEED_SSA"

echo "=== [2/5] Build Win32 libpionrt.a & Run test_rt.c ==="
CC="$CC" sh "$ROOT_DIR/scripts/build-runtime.sh" --out-dir "$OUT_DIR" --cli
need_built "[2/5] build-runtime.sh" "$OUT_DIR/libpionrt.a" "$OUT_DIR/libpionrt_cli.a" \
  "$OUT_DIR/libpionrt_simd.a" "$OUT_DIR/pion_cli.o"

seg_mark "[2/5] runtime build"
bg_task_join qbe_build
need_built "[1/5] build-qbe.sh" "$OUT_DIR/qbe.exe"

seg_mark "[1/5] QBE build"
bg_task_join seed

# Overlap the runtime tests with the seed bootstrap.
bg_task test_rt "test_rt (runtime unit + MT + TCP loopback)" sh -euc '
  CC="$1"
  RT_DIR="$2"
  OUT_DIR="$3"
  TMP_DIR="$4/test_rt"
  . "$RT_DIR/../scripts/need-built.sh"
  mkdir -p "$TMP_DIR"
  # All children belong to the test_rt Job Object. On a failed wait the
  # wrapper tears down any outstanding builds before reporting the failure.
  join_build() {
    rc=0
    wait "$1" || rc=$?
    cat "$TMP_DIR/$2.log"
    if [ "$rc" -ne 0 ]; then
      echo "FAIL: compiling $2 (exit $rc)" >&2
      exit "$rc"
    fi
  }
  "$CC" -std=c11 -O2 -Wall -Wextra -Werror -I"$RT_DIR" \
    "$RT_DIR/test_rt.c" "$OUT_DIR/pion_cli.o" "$OUT_DIR/libpionrt_cli.a" -lm -lws2_32 -o "$TMP_DIR/test_rt_win.exe" > "$TMP_DIR/rt.log" 2>&1 &
  rt_pid=$!
  "$CC" -std=c11 -O2 -DPION_TEST_SCOPE_REAP_HOOK -DPION_TEST_IMMORTAL_ASCII_HOOK -Wall -Wextra -Werror -I"$RT_DIR" \
    "$RT_DIR/pion_rt.c" "$RT_DIR/pion_math.c" "$RT_DIR/pion_budget_stub.c" "$OUT_DIR/pion_cli.o" "$RT_DIR/test_rt.c" "$OUT_DIR/libpionrt_cli.a" -lm -lws2_32 -o "$TMP_DIR/test_rt_reap_win.exe" > "$TMP_DIR/reap.log" 2>&1 &
  reap_pid=$!
  "$CC" -std=c11 -O2 -Wall -Wextra -Werror -I"$RT_DIR" \
    '\''-DPION_RT_ALLOC_HEADER="test_alloc_hooks.h"'\'' \
    -DPION_RT_MALLOC=pion_test_hook_malloc \
    -DPION_RT_CALLOC=pion_test_hook_calloc \
    -DPION_RT_REALLOC=pion_test_hook_realloc \
    -DPION_RT_FREE=pion_test_hook_free \
    "$RT_DIR/pion_rt.c" "$RT_DIR/test_alloc_hooks.c" -lm -lws2_32 -o "$TMP_DIR/test_alloc_hooks_win.exe" > "$TMP_DIR/hooks.log" 2>&1 &
  hooks_pid=$!
  (
    _EXTRA_HOOK_FLAGS='\''-DPION_RT_ALLOC_HEADER="test_alloc_hooks.h" -DPION_RT_MALLOC=pion_test_hook_malloc -DPION_RT_CALLOC=pion_test_hook_calloc -DPION_RT_REALLOC=pion_test_hook_realloc -DPION_RT_FREE=pion_test_hook_free'\''
    CC="$CC" PION_RT_EXTRA_CFLAGS="$_EXTRA_HOOK_FLAGS" \
      sh "$RT_DIR/../scripts/build-runtime.sh" --rt-lib "$TMP_DIR/libpionrt_hooks_win.a" --no-size-gate
    need_built build-runtime.sh "$TMP_DIR/libpionrt_hooks_win.a"
    "$CC" -std=c11 -O2 -Wall -Wextra -Werror -I"$RT_DIR" \
      "$RT_DIR/test_alloc_hooks.c" "$TMP_DIR/libpionrt_hooks_win.a" -lm -lws2_32 -o "$TMP_DIR/test_alloc_hooks_archive_win.exe"
  ) > "$TMP_DIR/archive.log" 2>&1 &
  archive_pid=$!
  "$CC" -std=c11 -O2 -ffp-contract=off -Wall -Wextra -Werror -I"$RT_DIR" \
    "$RT_DIR/test_simd.c" "$OUT_DIR/libpionrt_simd.a" -o "$TMP_DIR/test_simd_win.exe" > "$TMP_DIR/simd.log" 2>&1 &
  simd_pid=$!
  (
    if "$CC" -std=c11 -fsyntax-only -I"$RT_DIR" -DPION_RT_MALLOC=malloc "$RT_DIR/pion_rt.c" 2>/dev/null; then
      echo "FAIL: partial PION_RT_MALLOC override compiled without error" >&2
      exit 1
    fi
  ) > "$TMP_DIR/negative.log" 2>&1 &
  negative_pid=$!

  join_build "$rt_pid" rt
  join_build "$reap_pid" reap
  join_build "$hooks_pid" hooks
  join_build "$archive_pid" archive
  join_build "$simd_pid" simd
  join_build "$negative_pid" negative

  if ! "$TMP_DIR/test_rt_win.exe" > "$TMP_DIR/test_rt.out" 2>&1; then
    cat "$TMP_DIR/test_rt.out"
    exit 1
  fi
  cat "$TMP_DIR/test_rt.out"
  grep -q "tcp_loopback_mt (4 concurrent TCP clients on 127.0.0.1" "$TMP_DIR/test_rt.out" || {
    echo "FAIL: tcp_loopback_mt did not run the real 127.0.0.1 TCP loopback on Windows" >&2
    exit 1
  }
  python3 -S "$RT_DIR/../scripts/test-image-id.py" "$TMP_DIR/test_rt_win.exe"
  "$TMP_DIR/test_rt_win.exe" --slab-subpage
  "$TMP_DIR/test_rt_win.exe" --immortal-ascii-mt
  "$TMP_DIR/test_rt_reap_win.exe" --scope-reap
  "$TMP_DIR/test_rt_reap_win.exe" --slab-subpage
  "$TMP_DIR/test_rt_reap_win.exe" --immortal-ascii-mt
  "$TMP_DIR/test_rt_reap_win.exe" --immortal-ascii-state1-fallback
  # The whole suite again with the hooks in: test_rt_win.exe links the shipped
  # runtime, so it skips every check that needs one.
  hook_start=$(date +%s)
  if ! "$TMP_DIR/test_rt_reap_win.exe" > "$TMP_DIR/test_rt_hooks.out" 2>&1; then
    cat "$TMP_DIR/test_rt_hooks.out"
    exit 1
  fi
  sed "s/^/[hooks] /" "$TMP_DIR/test_rt_hooks.out"
  echo "[hooks] test_rt with test hooks: $(( $(date +%s) - hook_start )) s"
  "$TMP_DIR/test_alloc_hooks_win.exe"
  "$TMP_DIR/test_alloc_hooks_archive_win.exe"
  "$TMP_DIR/test_simd_win.exe" || { echo "FAIL: test_simd_win.exe exited $?" >&2; exit 1; }
' test_rt "$CC" "$RT_DIR" "$OUT_DIR" "$TMP_DIR"

echo "=== [3/5] Native Windows ${WIN_ARCH} pionc Bootstrap from bootstrap/pionc-seed.ssa.gz ==="
gate_clock; T_B0=$GATE_MS
# Direct PE/COFF .obj from QBE for both arm64_win and amd64_win (bypasses external assembler).
"$OUT_DIR/qbe.exe" -t "$WIN_QBE_T" --obj -o "$TMP_DIR/pionc_win.o" "$SEED_SSA"
gate_clock; T_BQ=$GATE_MS
"$CC" "$TMP_DIR/pionc_win.o" "$OUT_DIR/libpionrt_simd.a" "$OUT_DIR/libpionrt_cli.a" -lm -lws2_32 -Wl,--stack,16777216 -o "$OUT_DIR/pionc_win.exe"
gate_clock; T_B1=$GATE_MS
PIONC_SIZE="$(wc -c < "$OUT_DIR/pionc_win.exe" | tr -d ' ')"
echo "Native Windows ${WIN_ARCH} pionc_win.exe: qbe=$((T_BQ - T_B0))ms, assemble+link=$((T_B1 - T_BQ))ms, size=${PIONC_SIZE} bytes"
"$OUT_DIR/pionc_win.exe" --version
seg_mark "[3/5] Stage 0 from the seed"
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
gate_clock; T_S3_0=$GATE_MS
(cd "$ROOT_DIR" && PION_RT_LIB="$OUT_DIR/libpionrt_cli.a" PION_NO_PROVENANCE=1 PION_CACHE_DIR="$TMP_DIR/cas_win_s3" "$OUT_DIR/pionc_win.exe" build \
  --emit-ssa "$TMP_DIR/win_stage3.ssa" \
  -o "$TMP_DIR/pionc_win_s3.exe" \
  compiler/src/core \
  compiler/src/cli)
gate_clock; T_S3_1=$GATE_MS
S3_SIZE="$(wc -c < "$TMP_DIR/pionc_win_s3.exe" | tr -d ' ')"
seg_mark "[4/5] Stage 3"
echo "Windows ${WIN_ARCH} native self-host Stage 3: build=$((T_S3_1 - T_S3_0))ms, binary=${S3_SIZE} bytes"

bg_task s3_smoke "Stage 3 smoke" env PION_CACHE_DIR="$TMP_DIR/cas_s3_smoke" PION_FS_TRISTATE_DIR="$TMP_DIR/s3_smoke_fs" sh -euc '
  ROOT_DIR="$1"
  TMP_DIR="$2"
  CC="$3"
  mkdir -p "$PION_CACHE_DIR" "$PION_FS_TRISTATE_DIR"
  HELLO_OUT="$("$TMP_DIR/pionc_win_s3.exe" run "$ROOT_DIR/tests/e2e/hello.pion" | tr -d '\''\r'\'')"
  echo "pionc_win_s3 run hello -> $HELLO_OUT"
  case "$HELLO_OUT" in
    *hello*) ;;
    *) echo "FAIL: pionc_win_s3 run hello.pion output mismatch: '\''$HELLO_OUT'\''" >&2; exit 1 ;;
  esac
  # Size ratchet (benchmarks/example-size.tsv): the floor every program pays here.
  "$TMP_DIR/pionc_win_s3.exe" build --release -o "$TMP_DIR/hello_size.exe" "$ROOT_DIR/benchmarks/pion/hello.pion"
  CC="$CC" sh "$ROOT_DIR/scripts/check-example-size.sh" hello "$TMP_DIR/hello_size.exe"
  FSTRI_OUT="$("$TMP_DIR/pionc_win_s3.exe" run "$ROOT_DIR/tests/e2e/fs_tristate_io.pion" | tr -d '\''\r'\'')"
  [ "$FSTRI_OUT" = "fs_tristate_io ok" ] || { echo "FAIL: fs_tristate_io Windows native mismatch: '\''$FSTRI_OUT'\''" >&2; exit 1; }
  if command -v node >/dev/null 2>&1; then
    FSTRI_W_OUT="$("$TMP_DIR/pionc_win_s3.exe" run --target wasm32 "$ROOT_DIR/tests/e2e/fs_tristate_io.pion" | tr -d '\''\r'\'')"
    [ "$FSTRI_W_OUT" = "fs_tristate_io ok" ] || { echo "FAIL: fs_tristate_io Windows wasm32 mismatch: '\''$FSTRI_W_OUT'\''" >&2; exit 1; }
  fi
' s3_smoke "$ROOT_DIR" "$TMP_DIR" "$CC"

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
gate_clock; T_S4_0=$GATE_MS
(cd "$ROOT_DIR" && PION_RT_LIB="$OUT_DIR/libpionrt_cli.a" PION_NO_PROVENANCE=1 PION_CACHE_DIR="$TMP_DIR/cas_win_s4" "$TMP_DIR/pionc_win_s3.exe" build \
  --emit-ssa "$TMP_DIR/win_stage4.ssa" \
  -o "$TMP_DIR/pionc_win_s4.exe" \
  compiler/src/core \
  compiler/src/cli)
gate_clock; T_S4_1=$GATE_MS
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
  (cd "$ROOT_DIR" && PION_RT_LIB="$OUT_DIR/libpionrt_cli.a" PION_NO_PROVENANCE=1 PION_CACHE_DIR="$TMP_DIR/cas_win_s5" "$TMP_DIR/pionc_win_s4.exe" build \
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

cp "$TMP_DIR/pionc_win_s4.exe" "$OUT_DIR/pionc_win.exe"
PIONC="$OUT_DIR/pionc_win.exe"

# The fixed-point compiler is final. Stage privately while required checks
# and the post command run, leaving the upload decision to the workflow.
if [ "$MODE" = "bootstrap" ] && [ "${STAGE_TOOLCHAIN:-}" = true ]; then
  cd "$ROOT_DIR"
  . "$ROOT_DIR/scripts/ci-overlap-stage.sh"
  start_stage "$OUT_DIR/pionc_win.exe"
fi

# The text assembly of both stages must be identical too: two more QBE runs over
# the whole compiler, overlapped with [4.5/5] / [5/5] and joined before exit.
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

# Both Stage 4 checks run in isolated temporary directories with private caches,
# so overlap them with private staging, fp_asm and [4.5/5] (joined before exit).
bg_task s4_repro "Stage 4 reproducibility" python3 -S "$ROOT_DIR/scripts/test-repro.py" "$TMP_DIR/pionc_win_s4.exe"
bg_task s4_prov "Stage 4 provenance" env CC="$CC" python3 -S "$ROOT_DIR/scripts/test-provenance.py" "$TMP_DIR/pionc_win_s4.exe"

echo "=== [4.5/5] Windows Multi-Unit Parallel direct_obj build --release (no --emit-ssa) ==="
# Exercises the parallel `direct_obj && jobs > 1` `ssa_tmp/.pion_ws.*` write + concurrent
# `qbe.exe --obj-batch` path on Windows (caught by monoid#10057 when `_wfopen` leaked
# inheritable handles into sibling `CreateProcessA` children).
WIN_PAR_DIR="$TMP_DIR/win_par_units"
mkdir -p "$WIN_PAR_DIR/src"
WIN_PAR_EXPECTED="$(python3 -S - "$WIN_PAR_DIR/src" <<'PY'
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
  bg_task_join test_rt
  seg_mark "test_rt join"
  bg_task_join s3_smoke
  bg_task_join p124
  bg_task_join s4_repro
  bg_task_join s4_prov
  bg_task_join fp_asm
  if [ "${PION_WIN_BOOTSTRAP_E2E:-0}" = 1 ]; then
    start_x64_package_tests
    bg_task_join diag_deps
    bg_task_join pkg_install
  fi

  echo "[PASS] Windows ${WIN_ARCH} (${WIN_QBE_T}) Stage ${FP_A} == Stage ${FP_B} ASM BIT-FOR-BIT IDENTICAL"
  echo "ALL WINDOWS ${WIN_ARCH} (${WIN_QBE_T}) BOOTSTRAP GATES PASSED!"
  gate_clock
  GATE_ELAPSED_S=$(( (GATE_MS - T_GATE_START) / 1000 ))
  echo "test-windows.sh --bootstrap-only duration: ${GATE_ELAPSED_S}s"
  if [ "$GATE_ELAPSED_S" -gt 60 ]; then
    if [ "${GITHUB_ACTIONS:-}" = "true" ]; then
      echo "::warning title=CI duration > 60s::test-windows.sh --bootstrap-only took ${GATE_ELAPSED_S}s (target <= 60s, hard timeout 180s)"
    fi
    echo "[WARN] test-windows.sh --bootstrap-only took ${GATE_ELAPSED_S}s (> 60s target)"
  fi
  post_rc=0
  if [ "$#" -gt 0 ]; then
    "$@" || post_rc=$?
  fi
  if [ -n "$stage_pid" ]; then
    join_stage
    stage_pid=""
  fi
  exit "$post_rc"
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
  python3 -S "$ROOT_DIR/scripts/bg-tasks-watchdog.py" "$JOB_START_EPOCH" "$_WD_TMP" "${PION_WIN_DEADLINE_SECS:-170}" \
    win_msvc_cstub_1.trace &
  DEADLINE_PID="$!"
fi
# PION_WIN_CPU_SAMPLE=1 (off by default): every core's busy share every 2 s
# (typeperf) from here to the join, summarised as `[CPU_SAMPLE]` lines there.
CPU_SAMPLER_PID=""
if [ "${PION_WIN_CPU_SAMPLE:-0}" = 1 ] && command -v typeperf.exe >/dev/null 2>&1; then
  gate_clock
  gate_seconds "$GATE_MS"
  CPU_SAMPLE_T0=$GATE_S
  MSYS_NO_PATHCONV=1 typeperf.exe '\Processor(*)\% Processor Time' -si 2 > "$TMP_DIR/cpu_sample.csv" 2>/dev/null &
  CPU_SAMPLER_PID="$!"
fi
# Wave 0: the steps that need none of the MSYS2 packages the CI job installs in
# the background (gcc, openssl, gzip, diffutils; only Python, the MSYS2 base
# shell tools, LLVM clang + MSVC, out/pionc_win.exe and out/qbe.exe), started
# before that install is joined below so they overlap it.
# The background-step registry itself, on the failure/hang paths a green run
# never takes (Windows Job Objects here; POSIX in the Linux bootstrap job).
bg_task bg_tasks_selftest "scripts/test-bg-tasks.sh" sh "$ROOT_DIR/scripts/test-bg-tasks.sh"
# setup-pion fetch/publish cases only a real Windows host can check (a pionc.exe stand-in
# downloaded, verified, unpacked, self-tested and moved into place; a wrong-platform package
# refused; hung self-tests and a hung publisher build killed through their job objects; the rest
# of that section runs in the Linux lint step). Pure Python stand-ins, no C compiler.
# bg_task (not bg_task_low) because it asserts wall-clock bounds, which a starved process
# would miss. Its non-toolchain cases (setup_pion_rest) start after the join: their real-pionc
# section probes gcc on PATH, which must not appear between two of their restores.
PIONC_W="$(cygpath -w "$PIONC")"
bg_task setup_pion_tc "scripts/test-setup-pion-ci.sh (toolchain-windows)" \
  env PION_SETUP_TEST_ONLY=toolchain-windows PION_SETUP_TEST_DEADLINE_S=60 sh "$ROOT_DIR/scripts/test-setup-pion-ci.sh"
# The cold MSVC build on its own CAS (LLVM clang/clang++ + the VS environment; its
# CAS keys hold clang's identity and the MSVC environment, nothing the install adds).
bg_task msvc_cstub "WIN_CSTUB_PAR MSVC" python3 -S "$ROOT_DIR/scripts/test-windows-msvc-cstub.py" \
  "$TMP_DIR" "$ROOT_DIR" "$PIONC" "$PION_QBE"
# The pionc CLI checks: five took 42 s in series. Balanced as docs + wasm-size (pure
# pionc, Wave 0) against diag compile + the two cache tests (Wave 2), each lane with
# its own fallback CAS.
cli_checks() {
  lane=$1
  shift
  bg_task "$lane" "pionc CLI checks ($*)" env PIONC_W="$PIONC_W" ROOT_DIR="$ROOT_DIR" \
    PION_CACHE_DIR="$TMP_DIR/cas_$lane" sh -eu -c '
      for check do
        t0=$(date +%s)
        python3 -S "$ROOT_DIR/tests/e2e/$check" "$PIONC_W"
        echo "[SUB_TIME] $check: $(( $(date +%s) - t0 ))s"
      done
    ' cli "$@"
}
cli_checks cli_docs pionc_docs/check.py diag_wasm_size/check.py
seg_mark "[5/5] start Wave 0"
# CI (ci.yml) installs gcc, openssl, gzip and diffutils in the background: join it
# here, failing closed (cleanup then stops Wave 0); every step below may need them.
if [ -n "${PION_WAIT_PACMAN_DIR:-}" ]; then
  sh "$ROOT_DIR/scripts/ci-join-pacman.sh" "$PION_WAIT_PACMAN_DIR" "after Wave 0 start"
  seg_mark "[5/5] join background pacman"
fi
if [ "$MODE" = e2e ] && [ "$WIN_QBE_T" = amd64_win ]; then
  start_x64_package_tests
fi
# The rest of scripts/test-setup-pion-ci.sh, with the contract check against this pionc.
bg_task setup_pion_rest "scripts/test-setup-pion-ci.sh (non-toolchain)" \
  env PION_SETUP_TEST_SKIP=toolchain PION_TEST_REAL_PIONC="$PIONC_W" sh "$ROOT_DIR/scripts/test-setup-pion-ci.sh"
# Wave 1: the long, independent steps overlap the rest of [5/5]: p98 (two
# >65,279-section COFF big-obj assemblies), p120 (Win64 xmm6..xmm15 ABI + COFF
# unwind + seed frame validation), the compiler unit tests and the std e2e runs;
# all are joined before the benchmarks. The std e2e steps share the gate's CAS
# ($PION_CACHE_DIR, also used by the std unit tests below) so a std package
# and its dependencies are compiled once per key, not once per step: concurrent
# pionc processes may share one CAS (atomic staging + kernel file locks, SPEC.md
# "Decoupled dependency caches"), and none of these steps asserts CAS hits or
# misses on it (the ones that do use their own directories).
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
bg_task_low prebuilt "tests/e2e/prebuilt/run_e2e.sh" env CC="$CC" sh "$ROOT_DIR/tests/e2e/prebuilt/run_e2e.sh" "$PIONC"
# Thread ownership of mutable globals and of borrowed C export parameters end to
# end on Windows threads: Pion objects built by this pionc, C hosts linked by $CC
# against $PION_RT_LIB (the fixtures of mut_global_mt_owned/run_e2e.sh [4/6] and
# [6/6]); test_rt above only covers the runtime calls themselves.
bg_task_low mgo_win "tests/e2e/mut_global_mt_owned/run_windows.sh" env CC="$CC" \
  sh "$ROOT_DIR/tests/e2e/mut_global_mt_owned/run_windows.sh" "$PIONC"
if [ "$WIN_QBE_T" = amd64_win ]; then
  bg_task_low rc_incremental "Windows RC incremental link" sh "$ROOT_DIR/tests/e2e/wave_l1a_soundness/rc_incremental.sh" "$PIONC"
fi
bg_task_low core_test "compiler unit tests" env PION_CACHE_DIR="$TMP_DIR/cas_core" \
  sh "$ROOT_DIR/scripts/core-test.sh" "$PIONC"
# std/tls and std/fetch e2e: off the critical path and only generous socket
# timeouts (seconds), so below normal priority; at normal priority they starved
# WIN_CSTUB_PAR MSVC's cold build in Wave 1 (env +13 s -> runtime MISS +80 s).
if command -v openssl >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1; then
  bg_task_low tls "std/tls e2e" \
    sh "$ROOT_DIR/std/tls/e2e/run_e2e.sh" "$PIONC"
  # Certificate verification (untrusted, wrong host, expired) beside the client
  # e2e. The probe can reuse the same std packages as the client.
  bg_task_low tls_verify "std/tls verify e2e" \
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
# std/thread has a step of its own too: with its stress loops on it starts
# about 1300 processes, which would end the chain long after every other step.
STD_E2E_CHAIN=""
STD_E2E_JSON=""
STD_E2E_THREAD=""
for _p in $STD_E2E_REST; do
  case "$_p" in
    std/json) STD_E2E_JSON="$_p" ;;
    std/thread) STD_E2E_THREAD="$_p" ;;
    *) STD_E2E_CHAIN="$STD_E2E_CHAIN $_p" ;;
  esac
done
bg_task std_rest "std e2e ($(echo $STD_E2E_CHAIN))" \
  sh -eu -c 'R="$1"; P="$2"; shift 2; for PKG in "$@"; do T0=$(date +%s); sh "$R/$PKG/e2e/run_e2e.sh" "$P"; echo "[SUB_TIME] $PKG e2e: $(( $(date +%s) - T0 ))s"; done' \
  sh "$ROOT_DIR" "$PIONC" $STD_E2E_CHAIN
if [ -n "$STD_E2E_JSON" ]; then
  bg_task std_json "std e2e (std/json)" sh "$ROOT_DIR/std/json/e2e/run_e2e.sh" "$PIONC"
fi
if [ -n "$STD_E2E_THREAD" ]; then
  bg_task std_thread "std e2e (std/thread)" sh "$ROOT_DIR/std/thread/e2e/run_e2e.sh" "$PIONC"
fi
if command -v openssl >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1; then
  # std/fetch over loopback (Schannel has no server side: HTTPS cases skipped).
  bg_task_low fetch "std/fetch e2e" \
    sh "$ROOT_DIR/std/fetch/e2e/run_e2e.sh" "$PIONC"
fi

if command -v python3 >/dev/null 2>&1; then
  # Shards 2/4 and 3/4 are POSIX-only (IS_WIN=0). Launch both Windows shards
  # (1/4 normal priority, 0/4 low priority) in Wave 1 so shard 0/4 does not wait
  # behind the ~55 s std unit tests and tail past bg_task_join_all.
  bg_task p144_1 "tests/e2e/p144_unit_chunk_action_cache/run_e2e.sh [1/4]" env PION_SHARD=1/4 sh "$ROOT_DIR/tests/e2e/p144_unit_chunk_action_cache/run_e2e.sh" "$PIONC"
  bg_task_low p144_0 "tests/e2e/p144_unit_chunk_action_cache/run_e2e.sh [0/4]" env PION_SHARD=0/4 sh "$ROOT_DIR/tests/e2e/p144_unit_chunk_action_cache/run_e2e.sh" "$PIONC"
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
# 107 s run of ed295f4). bg_task (not bg_task_low): it asserts wall-clock
# upper bounds (localhost < 1.5 s, fallback < 2 s), which a starved process would miss.
bg_task dial_unit "std/dial unit tests" sh -euc '
  _rc=0
  J="$("$1" test --json "$2/std/dial")" || _rc=$?
  echo "pionc_win test --json std/dial -> $J"
  [ "$_rc" -eq 0 ] || exit "$_rc"
  printf "%s" "$J" | grep -q "\"ok\":true"
  printf "%s" "$J" | grep -q "\"failed\":0"
' sh "$PIONC" "$ROOT_DIR"
# The unit tests share the gate CAS, as do the other std workers. Nothing
# below consumes their output. Keep the junction and git fixtures in the
# foreground and let the registry collect the unit report and exit status.
# shellcheck disable=SC2086
bg_task std_unit "std unit tests" sh "$ROOT_DIR/scripts/test-windows-std.sh" "$PIONC" "$ROOT_DIR" \
  "$TMP_DIR/std_unit.txt" $STD_UNIT
seg_mark "[5/5] start std unit tests"
# Wave 2: overlap the two MinGW cstub suites and remaining CLI checks with the
# foreground smokes (p144 [0/4] and [1/4] already started in Wave 1).
# Keep the MinGW cstub suites serial within one worker on the four-core runner.
bg_task cstub "Windows cstub CAS + parallel cstub CAS (MinGW)" \
  sh "$ROOT_DIR/scripts/test-windows-cstub.sh" "$PIONC" "$TMP_DIR/cstub"
# The other pionc CLI lane (docs + wasm-size started in Wave 0).
cli_checks cli_cache diag_compile/check.py cas_orphan_gc_and_quota/run_windows_e2e.py cache_pack_ci_and_key/run_e2e.py
seg_mark "[5/5] start cstub + CLI checks"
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
  JUNC_REAL_WIN="$(python3 -S -c 'import os, sys; print(os.path.abspath(sys.argv[1]))' "$JUNC_REAL")"
  JUNC_LINK_WIN="$(python3 -S -c 'import os, sys; print(os.path.abspath(sys.argv[1]))' "$JUNC_LINK")"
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

# V1 benchmark checksums (`run --release`, timings printed for reference only):
# launched here so it overlaps locked git dependency
# and the tail of the other background steps (joined by bg_task_join_all below).
bg_task bench "V1 benchmark checksums" env PIONC="$PIONC" ROOT_DIR="$ROOT_DIR" sh -eu -c '
  ms() {
    _t="$(date +%s%N 2>/dev/null || true)"
    case "$_t" in
      "" | *[!0-9]*) python3 -S -c "import time; print(int(time.time()*1000))" ;;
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
python3 -S - "$TMP_DIR/win_git_fetch.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d.get("ok") is True, d
by_name = {p["name"]: p for p in d.get("packages", [])}
assert by_name.get("win_gdep", {}).get("source") == "git", by_name
PY
cat > "$WIN_GIT_APP/win_gapp_test.pion" <<'EOF'
test "win_gapp_ok" { debug_assert(1 + 1 == 2, "ok") }
EOF
printf 'test "win_gapp_src" { debug_assert(true, "ok") }\n' > "$WIN_GIT_APP/src/in_src_test.pion"
env -u MSYS PATH="$WIN_GIT_PATH" PION_CACHE_DIR="$WIN_GIT_CAS" "$PIONC" test --no-run --deps --json "$WIN_GIT_APP" >"$TMP_DIR/win_git_norun.json"
env -u MSYS PATH="$WIN_GIT_PATH" PION_CACHE_DIR="$WIN_GIT_CAS" "$PIONC" test --no-run --deps --json "$(cygpath -w "$WIN_GIT_APP")" >"$TMP_DIR/win_git_norun_w.json"
python3 -S - "$TMP_DIR/win_git_norun.json" "$TMP_DIR/win_git_norun_w.json" <<'PY'
import json, sys
for path in sys.argv[1:]:
    d = json.load(open(path))
    assert d.get("ok") is True and d.get("no_run") is True, d
    assert "win_gdep" not in d.get("packages", []), d
    assert len(d.get("binaries", [])) == 1 and d["binaries"][0]["package"] == "win_gapp", d
    # Relative to the package, with `/`, however the target is written.
    b = d["binaries"][0]
    assert sorted(zip(b["tests"], b["files"])) == [("win_gapp_ok", "win_gapp_test.pion"), ("win_gapp_src", "src/in_src_test.pion")], d
PY
rm -f "$WIN_GIT_APP/win_gapp_test.pion" "$WIN_GIT_APP/src/in_src_test.pion"
python3 -S - "$(cygpath -w "$WIN_CO_FILE")" <<'PY'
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
python3 -S - "$(cygpath -w "$WIN_CO_FILE2")" <<'PY'
import ctypes, sys
p = sys.argv[1]
attrs = ctypes.windll.kernel32.GetFileAttributesW(p)
assert attrs != 0xFFFFFFFF and (attrs & 0x1), f"FAIL: expected FILE_ATTRIBUTE_READONLY on {p}, attrs={hex(attrs)}"
PY
WIN_GIT_OUT="$("$TMP_DIR/win_gapp.exe" | tr -d '\r')"
[ "$WIN_GIT_OUT" = "wingit=77" ] || { echo "FAIL: WIN_GIT_DEP output mismatch: '$WIN_GIT_OUT'" >&2; cat "$TMP_DIR/win_git_build.err" >&2; exit 1; }
# A `\ws\m` argument is resolved against the root of the current drive, which may
# be a `subst` one: the native-access error must name the enclosing workspace's
# manifest whichever way the member is spelled (denied at load, nothing is built).
# Member `j` is a junction to a directory outside the workspace: links below the
# drive root are kept as written, or the workspace would not be found.
WIN_NAT_WS="$WIN_GIT_DIR/nat_ws"
mkdir -p "$WIN_NAT_WS/m/src"
printf 'extern "C" fn c_abs(x : Int) -> Int = "abs"\npub fn answer() -> Int { unsafe { c_abs(77) } }\n' > "$WIN_GIT_REPO/src/lib.pion"
PATH="$WIN_GIT_PATH" git -C "$WIN_GIT_REPO" commit -q -am "native win_gdep"
WIN_NAT_REV="$(PATH="$WIN_GIT_PATH" git -C "$WIN_GIT_REPO" rev-parse HEAD)"
printf '[workspace]\nmembers = ["m", "j"]\n' > "$WIN_NAT_WS/pion.toml"
cat > "$WIN_NAT_WS/m/pion.toml" <<EOF
[package]
name = "win_nat"
version = "0.1.0"

[dependencies]
win_gdep = { git = "$WIN_GIT_URL", rev = "$WIN_NAT_REV" }
EOF
cp "$WIN_GIT_APP/src/main.pion" "$WIN_NAT_WS/m/src/main.pion"
cp -R "$WIN_NAT_WS/m" "$WIN_GIT_DIR/nat_out"
sed 's/win_nat/win_nat_out/' "$WIN_NAT_WS/m/pion.toml" > "$WIN_GIT_DIR/nat_out/pion.toml"
WIN_NAT_J="$(cygpath -aw "$WIN_NAT_WS")\\j"
MSYS_NO_PATHCONV=1 cmd /c mklink /J "$WIN_NAT_J" "$(cygpath -aw "$WIN_GIT_DIR/nat_out")" >/dev/null
# The workspace at the root of a drive owns its members only, also when the
# current directory of that drive is the package asked about.
WIN_DRV_WS="$WIN_GIT_DIR/drv_ws"
for WIN_DRV_P in listed unlisted dep; do
  mkdir -p "$WIN_DRV_WS/$WIN_DRV_P/src"
  printf '[package]\nname = "%s"\nversion = "0.1.0"\n' "$WIN_DRV_P" > "$WIN_DRV_WS/$WIN_DRV_P/pion.toml"
  printf 'pub fn one() -> Int { 1 }\n' > "$WIN_DRV_WS/$WIN_DRV_P/src/lib.pion"
done
printf '\n[dependencies]\ndep = { workspace = true }\n' | tee -a "$WIN_DRV_WS/listed/pion.toml" >> "$WIN_DRV_WS/unlisted/pion.toml"
printf '[workspace]\nmembers = ["listed", "dep"]\n\n[workspace.dependencies]\ndep = { path = "dep" }\n' > "$WIN_DRV_WS/pion.toml"
# Native code of an external package needs the manifest at the drive root to
# allow it, also when the current directory of that drive is that package.
WIN_AUTH_DIR="$WIN_GIT_DIR/drv_auth"
WIN_AUTH_EXT="cache/git/checkouts/1111111111111111111111111111111111111111"
mkdir -p "$WIN_AUTH_DIR/src" "$WIN_AUTH_DIR/$WIN_AUTH_EXT/src"
printf '[package]\nname = "auth_app"\nversion = "0.1.0"\n\n[dependencies]\nauth_ext = { path = "%s" }\n' "$WIN_AUTH_EXT" > "$WIN_AUTH_DIR/pion.toml"
printf 'pub fn one() -> Int { 1 }\n' > "$WIN_AUTH_DIR/src/lib.pion"
printf '[package]\nname = "auth_ext"\nversion = "0.1.0"\n' > "$WIN_AUTH_DIR/$WIN_AUTH_EXT/pion.toml"
cp "$WIN_GIT_REPO/src/lib.pion" "$WIN_AUTH_DIR/$WIN_AUTH_EXT/src/lib.pion"
env -u MSYS PATH="$WIN_GIT_PATH" PION_CACHE_DIR="$WIN_GIT_CAS" python3 -S - "$(cygpath -w "$PIONC")" "$(cygpath -aw "$WIN_NAT_WS")" "$(cygpath -aw "$WIN_DRV_WS")" "$(cygpath -aw "$WIN_AUTH_DIR")" "$WIN_AUTH_EXT" <<'PY'
import os, re, subprocess, sys
pionc, ws, drv_ws, auth, ext = sys.argv[1:]
drive = next(d + ":" for d in "ZYXWVUTSRQP" if not os.path.exists(d + ":\\"))
def named(arg, cwd, ws=ws, **env):
    r = subprocess.run([pionc, "check", arg], cwd=cwd, env={**os.environ, **env}, capture_output=True, text=True, encoding="utf-8")
    out = r.stdout + r.stderr
    m = re.search(r"in root pion\.toml \((.+?pion\.toml)\)", out)
    assert r.returncode != 0 and "E_EXTERNAL_NATIVE_DENIED" in out and m, (arg, cwd, r.returncode, out)
    assert os.path.samefile(os.path.join(cwd, m.group(1)), os.path.join(ws, "pion.toml")), (arg, cwd, m.group(1))
for m in ("\\m", "\\j"):
    named(ws + m, ws)
    named(os.path.splitdrive(ws)[1] + m, ws)
subprocess.run(["subst", drive, ws], check=True)
try:
    for m in ("\\m", "\\j"):
        named(m, drive + "\\")
finally:
    subprocess.run(["subst", drive, "/D"], check=True)
subprocess.run(["subst", drive, drv_ws], check=True)
try:
    for cwd in ("\\", "\\listed", "\\unlisted"):
        for p in ("listed", "unlisted"):
            r = subprocess.run([pionc, "check", drive + "/" + p], cwd=drive + cwd, capture_output=True, text=True, encoding="utf-8")
            out = r.stdout + r.stderr
            ok = r.returncode == 0 if p == "listed" else r.returncode != 0 and "no enclosing [workspace] pion.toml found" in out
            assert ok, (cwd, p, r.returncode, out)
finally:
    subprocess.run(["subst", drive, "/D"], check=True)
subprocess.run(["subst", drive, auth], check=True)
try:
    for cwd in ("/", "/src", "/" + ext):
        for arg in (drive + "/", drive + "/pion.toml", drive + "\\pion.toml", "/", "\\", "/pion.toml", "\\pion.toml"):
            named(arg, drive + cwd, auth, PION_CACHE_DIR=drive + "\\cache")
    with open(os.path.join(auth, "pion.toml"), "a") as f:
        f.write('\n[native]\nallow_deps = ["auth_ext"]\n')
    for arg, cwd in ((a, c) for a in (drive + "/", "/", "\\") for c in ("/", "/" + ext)):
        subprocess.run([pionc, "check", arg], cwd=drive + cwd, env={**os.environ, "PION_CACHE_DIR": drive + "\\cache"}, check=True)
finally:
    subprocess.run(["subst", drive, "/D"], check=True)
PY
MSYS_NO_PATHCONV=1 cmd /c rmdir "$WIN_NAT_J"
echo "[PASS] Windows drive-root and subst workspace arguments name the workspace manifest"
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
WIN_PART_M="$(cygpath -m "$WIN_PART")"
WIN_ALIAS="$(cygpath -w "$WIN_TREE/alias")"
for target in "$WIN_TREE/missing" "$WIN_PART/outside" "$WIN_TREE/alias"; do
  MSYS_NO_PATHCONV=1 cmd /c mklink /J "$WIN_ALIAS" "$(cygpath -w "$target")" >/dev/null
  if PION_GIT_CACHE_DIR="$WIN_PART_M" "$PIONC" fetch --locked --offline "$WIN_MEMBER" >"$TMP_DIR/partial.log" 2>&1; then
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
  python3 -S - "$TMP_DIR/cpu_sample.csv" "$CPU_SAMPLE_T0" <<'PYEOF' || true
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
gate_clock
GATE_ELAPSED_S=$(( (GATE_MS - T_GATE_START) / 1000 ))
echo "test-windows.sh total duration: ${GATE_ELAPSED_S}s"
if [ "$GATE_ELAPSED_S" -gt 60 ]; then
  if [ "${GITHUB_ACTIONS:-}" = "true" ]; then
    echo "::warning title=CI duration > 60s::test-windows.sh took ${GATE_ELAPSED_S}s (target <= 60s, hard timeout 180s)"
  fi
  echo "[WARN] test-windows.sh took ${GATE_ELAPSED_S}s (> 60s target)"
fi
