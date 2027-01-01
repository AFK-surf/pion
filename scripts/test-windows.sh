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
# 2. _bg_py must launch with CREATE_SUSPENDED and gate ResumeThread behind
#    AssignProcessToJobObject (terminating + exiting on assign failure).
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

# 2. CreateProcessW must pass CREATE_SUSPENDED (0x4), and AssignProcessToJobObject
#    must guard ResumeThread with TerminateProcess + sys.exit on failure.
txt = open(sys.argv[2]).read()
m = re.search(r"_bg_py='\n(.*?)\n'\n", txt, re.S)
assert m, "missing _bg_py"
tree = ast.parse(m.group(1))
cp_flags = None
assign_if = None
resume_lines = []
for node in ast.walk(tree):
    if isinstance(node, ast.Call) and isinstance(node.func, ast.Attribute):
        if isinstance(node.func.value, ast.Name) and node.func.value.id == "k32":
            if node.func.attr == "CreateProcessW" and len(node.args) >= 6:
                cp_flags = ast.literal_eval(node.args[5])
            elif node.func.attr == "ResumeThread":
                resume_lines.append(node.lineno)
    if isinstance(node, ast.If) and isinstance(node.test, ast.UnaryOp) and isinstance(node.test.op, ast.Not):
        call = node.test.operand
        if (
            isinstance(call, ast.Call)
            and isinstance(call.func, ast.Attribute)
            and isinstance(call.func.value, ast.Name)
            and call.func.value.id == "k32"
            and call.func.attr == "AssignProcessToJobObject"
        ):
            assign_if = node
assert cp_flags is not None and (cp_flags & 0x4), f"FAIL: CreateProcessW missing CREATE_SUSPENDED (flags={cp_flags!r})"
assert assign_if is not None, "FAIL: missing `if not k32.AssignProcessToJobObject(...)` guard"
assert resume_lines and all(ln > assign_if.lineno for ln in resume_lines), (
    f"FAIL: ResumeThread (lines={resume_lines}) not gated behind AssignProcessToJobObject (line={assign_if.lineno})"
)
has_term = any(
    isinstance(n, ast.Call)
    and isinstance(n.func, ast.Attribute)
    and isinstance(n.func.value, ast.Name)
    and n.func.value.id == "k32"
    and n.func.attr == "TerminateProcess"
    for stmt in assign_if.body
    for n in ast.walk(stmt)
)
has_exit = any(
    isinstance(n, ast.Call)
    and isinstance(n.func, ast.Attribute)
    and isinstance(n.func.value, ast.Name)
    and n.func.value.id == "sys"
    and n.func.attr == "exit"
    for stmt in assign_if.body
    for n in ast.walk(stmt)
)
assert has_term and has_exit, f"FAIL: assign failure branch must call TerminateProcess and sys.exit (term={has_term}, exit={has_exit})"
print(f"[PASS] bg-lib Windows Job Object reparented-child cleanup & CREATE_SUSPENDED guard verified (child pid={pid} exited, flags=0x{cp_flags:x})")
PYEOF

  # 3. Normal-env AssignProcessToJobObject failure must fail closed with Win32 error and never run workload.
  # Shadow `shlex` via PYTHONPATH because bg-lib runs `python3 -S` (which skips sitecustomize.py
  # while still honoring PYTHONPATH ahead of stdlib).
  _inj_dir="$TMP_DIR/win_job_inject"
  _inj_marker="$TMP_DIR/win_job_inject.marker"
  _inj_log="$TMP_DIR/win_job_inject.log"
  mkdir -p "$_inj_dir"
  rm -f "$_inj_marker" "$_inj_log"
  cat > "$_inj_dir/shlex.py" <<'PYEOF'
import ctypes, importlib, os, sys
_here = os.path.normcase(os.path.abspath(os.path.dirname(__file__)))
_orig_path = list(sys.path)
sys.path = [p for p in _orig_path if os.path.normcase(os.path.abspath(p or ".")) != _here]
sys.modules.pop("shlex", None)
_real = importlib.import_module("shlex")
sys.path = _orig_path
sys.modules["shlex"] = _real
globals().update(_real.__dict__)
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
# Bound concurrent background tasks on the 4-vCPU runner (LPT-ordered below)
# so 30 job trees do not thrash the NT kernel, CAS index lock and wall-clock
# assertions; each task still uses at most PION_JOBS=2 internal workers (explicit
# --jobs flags override it, and diag_compile/check.py pops PION_JOBS itself).
PION_WIN_MAX_BG="${PION_WIN_MAX_BG:-6}"
# Reap background tasks whose command already wrote .t1 so finished steps
# never hog PION_WIN_MAX_BG slots or stall wait -n under load. Goes through
# bg_task_join so logs, [BG_TIME], registry removal and fail-closed status match.
bg_task_reap_done() {
  _rd_ids=""
  while IFS="$TAB" read -r _rd_i _rd_p _rd_l; do
    [ -n "$_rd_i" ] || continue
    if [ -s "$TMP_DIR/$_rd_i.log.t1" ]; then
      _rd_ids="${_rd_ids:+$_rd_ids }$_rd_i"
    fi
  done <<RDEOF
$BG_TASKS
RDEOF
  for _rd_i in $_rd_ids; do
    bg_task_join "$_rd_i"
  done
}
bg_queue_task() {
  bg_task_count
  if [ "$BG_TASK_COUNT" -ge "$PION_WIN_MAX_BG" ]; then
    bg_task_reap_done
    bg_task_count
  fi
  while [ "$BG_TASK_COUNT" -ge "$PION_WIN_MAX_BG" ]; do
    bg_task_wait_any
    bg_task_count
  done
  bg_task "$@"
}
bg_queue_task_low() {
  bg_task_count
  if [ "$BG_TASK_COUNT" -ge "$PION_WIN_MAX_BG" ]; then
    bg_task_reap_done
    bg_task_count
  fi
  while [ "$BG_TASK_COUNT" -ge "$PION_WIN_MAX_BG" ]; do
    bg_task_wait_any
    bg_task_count
  done
  bg_task_low "$@"
}
cli_check_one() {
  _cc_id="$1"
  _cc_rel="$2"
  bg_queue_task "$_cc_id" "pionc CLI check ($_cc_rel)" env PIONC_W="$PIONC_W" ROOT_DIR="$ROOT_DIR" \
    PION_CACHE_DIR="$TMP_DIR/cas_$_cc_id" python3 -S "$ROOT_DIR/tests/e2e/$_cc_rel" "$PIONC_W"
}
# Architecture-independent suites rebalanced from windows-x86_64-e2e to
# windows-arm64 (and run in local MODE=full) so zero tests are dropped while
# win_e stays under the 3-minute hard cap. Pass PION_JOBS=2 via env per task
# so it does not leak into caller steps or the windows-arm64 post command.
_WIN_EARLY_BG_TASKS=0
# Start the pionc-free, OUT_DIR-free bg-tasks self-test early at below-normal
# priority so it drains during QBE/runtime/bootstrap without starving builds.
# Keep setup_pion_tc at the end of enqueue_win_arch_indep_tests so its 60s
# deadline is never squeezed under heavy bootstrap contention.
start_win_early_arch_indep_tests() {
  _WIN_EARLY_BG_TASKS=1
  bg_task_low bg_tasks_selftest "scripts/test-bg-tasks.sh" sh "$ROOT_DIR/scripts/test-bg-tasks.sh"
}
start_fp_asm() {
  # The text assembly of both stages must be identical too: two more QBE runs over
  # the whole compiler, overlapped with [4.5/5] / [5/5] and joined before exit.
  "$1" fp_asm "Stage ${FP_A} == Stage ${FP_B} assembly" sh -euc '
    "$1" -t "$4" -o "$2.s" "$2.ssa" &
    PA=$!
    "$1" -t "$4" -o "$3.s" "$3.ssa" &
    PB=$!
    wait "$PA"
    wait "$PB"
    test -s "$2.s"
    cmp "$2.s" "$3.s"
  ' fp_asm "$OUT_DIR/qbe.exe" "$TMP_DIR/win_stage${FP_A}" "$TMP_DIR/win_stage${FP_B}" "$WIN_QBE_T"
}
start_s4_repro() {
  "$1" s4_repro "Stage 4 reproducibility" python3 -S "$ROOT_DIR/scripts/test-repro.py" "$TMP_DIR/pionc_win_s4.exe"
}
start_s4_prov() {
  "$1" s4_prov "Stage 4 provenance" env CC="$CC" python3 -S "$ROOT_DIR/scripts/test-provenance.py" "$TMP_DIR/pionc_win_s4.exe"
}
write_win_par_units_script() {
  cat > "$TMP_DIR/win_par_units.sh" <<'EOF'
set -eu
PIONC="$1"
WIN_PAR_DIR="$2"
TMP_DIR="$3"
WIN_ARCH="$4"
WIN_QBE_T="$5"
echo "=== [4.5/5] Windows Multi-Unit Parallel direct_obj build --release (no --emit-ssa) ==="
# Exercises the parallel `direct_obj && jobs > 1` `ssa_tmp/.pion_ws.*` write + concurrent
# `qbe.exe --obj-batch` path on Windows (caught by monoid#10057 when `_wfopen` leaked
# inheritable handles into sibling `CreateProcessA` children).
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
EOF
}
enqueue_win_arch_indep_tests() {
  _wq_prio="${1:-normal}"
  _wq_with_s4="${2:-0}"
  if [ "$_wq_prio" = low ]; then
    _wq_fn=bg_queue_task_low
  else
    _wq_fn=bg_queue_task
  fi
  _wq_pionc_w="$(cygpath -w "$PIONC")"
  _wq_have_py=0
  command -v python3 >/dev/null 2>&1 && _wq_have_py=1
  mkdir -p "$TMP_DIR/cas_pkg_install" "$TMP_DIR/cas_diag_deps"
  # Strict LPT order from measured windows-11-arm MQ 52855928820 (longest first):
  # p144_1 (36s), pkg_install (34s), p144_0 (33s), cli_diag_compile (33s),
  # diag_deps (22s), [s4_prov (21s)], setup_pion_rest (16s), cli_docs_docs (15s),
  # [fp_asm (10s), s4_repro (10s), win_par_units (5.6s)], [setup_pion_tc (3s)].
  if [ "$_wq_have_py" = 1 ]; then
    "$_wq_fn" p144_1 "tests/e2e/p144_unit_chunk_action_cache/run_e2e.sh [1/4]" env PION_JOBS=2 PION_SHARD=1/4 \
      sh "$ROOT_DIR/tests/e2e/p144_unit_chunk_action_cache/run_e2e.sh" "$PIONC"
  fi
  if [ "${_WIN_EARLY_BG_TASKS:-0}" != 1 ]; then
    "$_wq_fn" bg_tasks_selftest "scripts/test-bg-tasks.sh" sh "$ROOT_DIR/scripts/test-bg-tasks.sh"
  fi
  "$_wq_fn" pkg_install "tests/e2e/pkg_install/run_e2e.sh" env PION_JOBS=2 CC="$CC" \
    TMPDIR="$TMP_DIR/cas_pkg_install" PION_CACHE_DIR="$TMP_DIR/cas_pkg_install" \
    sh "$ROOT_DIR/tests/e2e/pkg_install/run_e2e.sh" "$PIONC"
  if [ "$_wq_have_py" = 1 ]; then
    "$_wq_fn" p144_0 "tests/e2e/p144_unit_chunk_action_cache/run_e2e.sh [0/4]" env PION_JOBS=2 PION_SHARD=0/4 \
      sh "$ROOT_DIR/tests/e2e/p144_unit_chunk_action_cache/run_e2e.sh" "$PIONC"
  fi
  "$_wq_fn" cli_diag_compile "pionc CLI check (diag_compile/check.py)" env PION_JOBS=2 PIONC_W="$_wq_pionc_w" \
    ROOT_DIR="$ROOT_DIR" PION_CACHE_DIR="$TMP_DIR/cas_cli_diag_compile" \
    python3 -S "$ROOT_DIR/tests/e2e/diag_compile/check.py" "$_wq_pionc_w"
  "$_wq_fn" diag_deps "tests/e2e/diag_deps/run_e2e.sh" env PION_JOBS=2 CC="$CC" \
    TMPDIR="$TMP_DIR/cas_diag_deps" PION_CACHE_DIR="$TMP_DIR/cas_diag_deps" \
    sh "$ROOT_DIR/tests/e2e/diag_deps/run_e2e.sh" "$PIONC"
  if [ "$_wq_with_s4" = with_s4 ]; then
    start_s4_prov "$_wq_fn"
  fi
  "$_wq_fn" setup_pion_rest "scripts/test-setup-pion-ci.sh (non-toolchain)" \
    env PION_JOBS=2 PION_SETUP_TEST_SKIP=toolchain PION_TEST_REAL_PIONC="$_wq_pionc_w" \
    sh "$ROOT_DIR/scripts/test-setup-pion-ci.sh"
  "$_wq_fn" cli_docs_docs "pionc CLI check (pionc_docs/check.py)" env PION_JOBS=2 PIONC_W="$_wq_pionc_w" \
    ROOT_DIR="$ROOT_DIR" PION_CACHE_DIR="$TMP_DIR/cas_cli_docs_docs" \
    python3 -S "$ROOT_DIR/tests/e2e/pionc_docs/check.py" "$_wq_pionc_w"
  if [ "$_wq_with_s4" = with_s4 ]; then
    start_fp_asm "$_wq_fn"
    start_s4_repro "$_wq_fn"
    write_win_par_units_script
    "$_wq_fn" win_par_units "[4.5/5] multi-unit parallel build" \
      sh "$TMP_DIR/win_par_units.sh" "$PIONC" "$TMP_DIR/win_par_units" "$TMP_DIR" "$WIN_ARCH" "$WIN_QBE_T"
  fi
  "$_wq_fn" setup_pion_tc "scripts/test-setup-pion-ci.sh (toolchain-windows)" \
    env PION_SETUP_TEST_ONLY=toolchain-windows PION_SETUP_TEST_DEADLINE_S=60 sh "$ROOT_DIR/scripts/test-setup-pion-ci.sh"
}

if [ "$MODE" != "e2e" ]; then
verify_bg_win_job

seg_mark "bg-lib Job Object probes"
echo "=== [1/5] Windows ${WIN_ARCH} Environment & QBE (T_${WIN_QBE_T}) Build ==="
uname -a
"$CC" --version | head -n 1
bg_task qbe_build "QBE build" env CC="$CC" sh "$ROOT_DIR/scripts/build-qbe.sh" "$OUT_DIR/qbe.exe"
SEED_SSA="$TMP_DIR/pionc-seed.ssa"
SEED_OVERRIDE_FLAG="$TMP_DIR/seed-used-override"
bg_task seed "unpack seed" sh -euc '
  repo_gz="$1"
  out_ssa="$2"
  override="$3"
  flag_file="$4"
  if [ -n "$override" ]; then
    if [ -f "$override" ] && [ -s "$override" ]; then
      case "$override" in
        *.gz)
          if gzip -dc "$override" > "$out_ssa" 2>/dev/null && [ -s "$out_ssa" ]; then
            echo "Using PION_STAGE0_SSA override: $override"
            printf "1\n" > "$flag_file"
            exit 0
          fi
          ;;
        *)
          if cp "$override" "$out_ssa" 2>/dev/null && [ -s "$out_ssa" ]; then
            echo "Using PION_STAGE0_SSA override: $override"
            printf "1\n" > "$flag_file"
            exit 0
          fi
          ;;
      esac
    fi
    echo "WARN: PION_STAGE0_SSA ($override) missing, empty, or corrupt; falling back to bootstrap/pionc-seed.ssa.gz" >&2
    rm -f "$out_ssa"
  fi
  gzip -dc "$repo_gz" > "$out_ssa"
  printf "0\n" > "$flag_file"
' seed "$ROOT_DIR/bootstrap/pionc-seed.ssa.gz" "$SEED_SSA" "${PION_STAGE0_SSA:-}" "$SEED_OVERRIDE_FLAG"

echo "=== [2/5] Build Win32 libpionrt.a & Run test_rt.c ==="
CC="$CC" sh "$ROOT_DIR/scripts/build-runtime.sh" --out-dir "$OUT_DIR" --cli
need_built "[2/5] build-runtime.sh" "$OUT_DIR/libpionrt.a" "$OUT_DIR/libpionrt_cli.a" \
  "$OUT_DIR/libpionrt_simd.a" "$OUT_DIR/pion_cli.o"

seg_mark "[2/5] runtime build"
if [ "$MODE" = full ] || { [ "$MODE" = bootstrap ] && [ "$WIN_QBE_T" = arm64_win ]; }; then
  start_win_early_arch_indep_tests
fi
bg_task_join qbe_build
need_built "[1/5] build-qbe.sh" "$OUT_DIR/qbe.exe"

seg_mark "[1/5] QBE build"
bg_task_join seed
USED_STAGE0_OVERRIDE=0
if [ -f "$SEED_OVERRIDE_FLAG" ]; then
  IFS= read -r USED_STAGE0_OVERRIDE < "$SEED_OVERRIDE_FLAG" || USED_STAGE0_OVERRIDE=0
fi

# Overlap the runtime tests with the seed bootstrap at below-normal priority
# so Stage 0/3/4 keep the 4 vCPUs on the critical path.
bg_task_low test_rt "test_rt (runtime unit + MT + TCP loopback)" sh -euc '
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
  (
    set -eu
    _reap_dir="$TMP_DIR/reap_obj"
    mkdir -p "$_reap_dir"
    "$CC" -std=c11 -O1 -DPION_TEST_SCOPE_REAP_HOOK -DPION_TEST_IMMORTAL_ASCII_HOOK -Wall -Wextra -Werror \
      -I"$RT_DIR" -c "$RT_DIR/pion_rt.c" -o "$_reap_dir/pion_rt.o"
    "$CC" -std=c11 -O1 -DPION_TEST_SCOPE_REAP_HOOK -DPION_TEST_IMMORTAL_ASCII_HOOK -Wall -Wextra -Werror \
      -I"$RT_DIR" -c "$RT_DIR/pion_math.c" -o "$_reap_dir/pion_math.o"
    "$CC" -std=c11 -O1 -DPION_TEST_SCOPE_REAP_HOOK -DPION_TEST_IMMORTAL_ASCII_HOOK -Wall -Wextra -Werror \
      -I"$RT_DIR" -c "$RT_DIR/pion_budget_stub.c" -o "$_reap_dir/pion_budget_stub.o"
    "$CC" -std=c11 -O0 -DPION_TEST_SCOPE_REAP_HOOK -DPION_TEST_IMMORTAL_ASCII_HOOK -Wall -Wextra -Werror \
      -I"$RT_DIR" -c "$RT_DIR/test_rt.c" -o "$_reap_dir/test_rt.o"
    "$CC" -std=c11 -O1 \
      "$_reap_dir/pion_rt.o" "$_reap_dir/pion_math.o" "$_reap_dir/pion_budget_stub.o" "$OUT_DIR/pion_cli.o" "$_reap_dir/test_rt.o" "$OUT_DIR/libpionrt_cli.a" -lm -lws2_32 -o "$TMP_DIR/test_rt_reap_win.exe"
  ) > "$TMP_DIR/reap.log" 2>&1 &
  reap_pid=$!
  "$CC" -std=c11 -O0 -Wall -Wextra -Werror -I"$RT_DIR" \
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
  # Only the hook-gated checks (plus the ST precondition): test_rt_win.exe
  # already ran the unhooked suite against the shipped runtime.
  hook_start=$(date +%s)
  if ! "$TMP_DIR/test_rt_reap_win.exe" --hooks-only > "$TMP_DIR/test_rt_hooks.out" 2>&1; then
    cat "$TMP_DIR/test_rt_hooks.out"
    exit 1
  fi
  sed "s/^/[hooks] /" "$TMP_DIR/test_rt_hooks.out"
  echo "[hooks] test_rt with test hooks (--hooks-only): $(( $(date +%s) - hook_start )) s"
  "$TMP_DIR/test_alloc_hooks_win.exe"
  "$TMP_DIR/test_alloc_hooks_archive_win.exe"
  "$TMP_DIR/test_simd_win.exe" || { echo "FAIL: test_simd_win.exe exited $?" >&2; exit 1; }
' test_rt "$CC" "$RT_DIR" "$OUT_DIR" "$TMP_DIR"

if [ "$USED_STAGE0_OVERRIDE" = "1" ]; then
  echo "=== [3/5] Native Windows ${WIN_ARCH} pionc Bootstrap from PION_STAGE0_SSA (${PION_STAGE0_SSA:-}) ==="
else
  echo "=== [3/5] Native Windows ${WIN_ARCH} pionc Bootstrap from bootstrap/pionc-seed.ssa.gz ==="
fi
build_win_stage0() {
  _ssa="$1"
  rm -f "$TMP_DIR/pionc_win.o" "$OUT_DIR/pionc_win.exe" || return 1
  # Direct PE/COFF .obj from QBE for both arm64_win and amd64_win (bypasses external assembler).
  "$OUT_DIR/qbe.exe" -t "$WIN_QBE_T" --obj -o "$TMP_DIR/pionc_win.o" "$_ssa" && {
    gate_clock || return 1
    T_BQ=$GATE_MS
    "$CC" "$TMP_DIR/pionc_win.o" "$OUT_DIR/libpionrt_simd.a" "$OUT_DIR/libpionrt_cli.a" -lm -lws2_32 -Wl,--stack,16777216 -o "$OUT_DIR/pionc_win.exe"
  }
}
bootstrap_win_s0_s3() {
  _ssa="$1"
  _cas_s3="$2"
  _cas_s0="$3"
  _s0_mark="[3/5] Stage 0 from the seed"
  [ "$#" -ge 4 ] && [ -n "$4" ] && _s0_mark="$4"
  rm -f "$TMP_DIR/pionc_win.o" "$OUT_DIR/pionc_win.exe" \
    "$TMP_DIR/win_stage3.ssa" "$TMP_DIR/pionc_win_s3.exe" || return 1
  rm -rf "$_cas_s3" "$_cas_s0" || return 1
  mkdir -p "$_cas_s3" "$_cas_s0" || return 1

  gate_clock || return 1
  T_B0=$GATE_MS
  T_BQ=$GATE_MS
  build_win_stage0 "$_ssa" || return 1
  gate_clock || return 1
  T_B1=$GATE_MS
  PIONC_SIZE="$(wc -c < "$OUT_DIR/pionc_win.exe" | tr -d ' ')" || return 1
  echo "Native Windows ${WIN_ARCH} pionc_win.exe: qbe=$((T_BQ - T_B0))ms, assemble+link=$((T_B1 - T_BQ))ms, size=${PIONC_SIZE} bytes"
  "$OUT_DIR/pionc_win.exe" --version || return 1
  seg_mark "$_s0_mark"

  export PION_QBE="$OUT_DIR/qbe.exe"
  export PION_RT_LIB="$OUT_DIR/libpionrt.a"
  export PION_CACHE_DIR="$_cas_s0"

  echo "=== [3.5/5] Windows single-file smoke (check) before Stage 3 ==="
  # Only `check` here: the seed's driver links without `-lws2_32`, so its `run`
  # cannot link on Windows; `run` is exercised with the Stage 3 binary below.
  "$OUT_DIR/pionc_win.exe" check --json "$ROOT_DIR/tests/frontend/ok_full.pion" || return 1
  echo

  echo "=== [4/5] Windows Native Self-Hosting Fixed-Point (Stage 3 == Stage 4) ==="
  gate_clock || return 1
  T_S3_0=$GATE_MS
  (cd "$ROOT_DIR" && PION_RT_LIB="$OUT_DIR/libpionrt_cli.a" PION_NO_PROVENANCE=1 PION_CACHE_DIR="$_cas_s3" "$OUT_DIR/pionc_win.exe" build \
    --emit-ssa "$TMP_DIR/win_stage3.ssa" \
    -o "$TMP_DIR/pionc_win_s3.exe" \
    compiler/src/core \
    compiler/src/cli) || return 1
  [ -s "$TMP_DIR/win_stage3.ssa" ] && [ -s "$TMP_DIR/pionc_win_s3.exe" ] || return 1
  gate_clock || return 1
  T_S3_1=$GATE_MS
  S3_SIZE="$(wc -c < "$TMP_DIR/pionc_win_s3.exe" | tr -d ' ')" || return 1
}
WIN_CAS_S3="$TMP_DIR/cas_win_s3"
WIN_CAS_S0="$TMP_DIR/cas_win"
if ! bootstrap_win_s0_s3 "$SEED_SSA" "$WIN_CAS_S3" "$WIN_CAS_S0"; then
  if [ "$USED_STAGE0_OVERRIDE" = "1" ]; then
    echo "WARN: Stage 0/3 bootstrap failed with PION_STAGE0_SSA (${PION_STAGE0_SSA:-}); falling back to bootstrap/pionc-seed.ssa.gz" >&2
    rm -f "$TMP_DIR/pionc_win.o" "$OUT_DIR/pionc_win.exe" \
      "$TMP_DIR/win_stage3.ssa" "$TMP_DIR/pionc_win_s3.exe"
    rm -rf "$WIN_CAS_S3" "$WIN_CAS_S0"
    WIN_CAS_S3="$TMP_DIR/cas_win_s3_fallback"
    WIN_CAS_S0="$TMP_DIR/cas_win_fallback"
    gzip -dc "$ROOT_DIR/bootstrap/pionc-seed.ssa.gz" > "$SEED_SSA"
    [ -s "$SEED_SSA" ]
    USED_STAGE0_OVERRIDE=0
    bootstrap_win_s0_s3 "$SEED_SSA" "$WIN_CAS_S3" "$WIN_CAS_S0" "[3/5] Stage 0 from the seed (fallback)"
  else
    exit 1
  fi
fi
seg_mark "[4/5] Stage 3"
echo "Windows ${WIN_ARCH} native self-host Stage 3: build=$((T_S3_1 - T_S3_0))ms, binary=${S3_SIZE} bytes"

# The C of std once, beside the runtime as a released toolchain carries it: pionc takes
# these objects for release-flag C, so the E2E suites, many with an empty cache of their
# own, do not compile the same ten files again. scripts/ci-toolchain.py also reuses them
# via PION_STD_C_OBJS instead of rebuilding them during packaging.
rm -rf "$OUT_DIR/std-c-obj"
bg_task std_c "prebuilt std C objects" env ROOT_DIR="$ROOT_DIR" CC="$CC" sh -euc '
  sh "$ROOT_DIR/scripts/build-std-c-objs.sh" --out-dir "$1" --target "$2"
  { "$CC" --version; as --version 2>/dev/null || true; } > "$1/lib/std-c-obj/built-with"
' std_c "$TMP_DIR/std_c" "$WIN_QBE_T"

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

bg_task_join std_c
rm -rf "$OUT_DIR/std-c-obj"
mv "$TMP_DIR/std_c/lib/std-c-obj" "$OUT_DIR/std-c-obj"

# Reap already-finished early tasks (bg_tasks_selftest, test_rt, s3_smoke, p124)
# before filling the ARM64 bootstrap queue so dead tasks never hold slots or
# stall wait -n under load.
if [ "$MODE" = bootstrap ] && [ "$WIN_QBE_T" = arm64_win ]; then
  bg_task_reap_done
  seg_mark "reap finished early tasks"
fi

# The fixed-point compiler is final. Stage privately while required checks
# and the post command run, leaving the upload decision to the workflow.
if [ "$MODE" = "bootstrap" ] && [ "${STAGE_TOOLCHAIN:-}" = true ]; then
  cd "$ROOT_DIR"
  . "$ROOT_DIR/scripts/ci-overlap-stage.sh"
  start_stage "$OUT_DIR/pionc_win.exe"
fi

if [ "$MODE" = bootstrap ] && [ "$WIN_QBE_T" = arm64_win ]; then
  # Schedule all post-Stage-4 checks together in LPT order at below-normal
  # priority within PION_WIN_MAX_BG so long suites start immediately without
  # waiting behind [4.5/5] or dead early slots, and without starving stage_pid.
  enqueue_win_arch_indep_tests low with_s4
else
  start_fp_asm bg_task
  # Both Stage 4 checks run in isolated temporary directories with private caches,
  # so overlap them with private staging, fp_asm and [4.5/5] (joined before exit).
  start_s4_repro bg_task
  start_s4_prov bg_task
  write_win_par_units_script
  sh "$TMP_DIR/win_par_units.sh" "$PIONC" "$TMP_DIR/win_par_units" "$TMP_DIR" "$WIN_ARCH" "$WIN_QBE_T"
  seg_mark "[4.5/5] multi-unit parallel build"
fi

if [ "$MODE" = "bootstrap" ]; then
  bg_task_join test_rt
  seg_mark "test_rt join"
  bg_task_join s3_smoke
  bg_task_join p124
  bg_task_join s4_repro
  bg_task_join s4_prov
  bg_task_join fp_asm
  while [ -n "$BG_TASKS" ]; do
    bg_task_wait_any
  done
  if [ "$WIN_QBE_T" = arm64_win ]; then
    seg_mark "arch-independent suites join"
  fi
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

# Warm immutable compiler/linker probes (`ccver/`) once per run so core-test.sh,
# embed_build_info, and isolated E2E caches skip redundant cold `gcc.exe` probes.
# Defined at top level for both full and --e2e-only modes; called after pacman
# finishes so MSYS2 gcc is already installed on CI runners.
_tw_ccver_nonempty() {
  [ -n "${1:-}" ] && [ -d "$1" ] || return 1
  for _tw_cf in "$1"/*; do
    [ -f "$_tw_cf" ] && return 0
  done
  return 1
}
_tw_path_m() {
  if command -v cygpath >/dev/null 2>&1; then
    cygpath -m "$1"
  else
    printf '%s' "$1"
  fi
}
_tw_ensure_ccver_seed() {
  [ -z "${TOOLCHAINS:-}" ] || return 0
  ! _tw_ccver_nonempty "${PION_E2E_CCVER_SEED:-}" || return 0
  if [ -n "${PION_CACHE_DIR:-}" ] && _tw_ccver_nonempty "$PION_CACHE_DIR/ccver"; then
    export PION_E2E_CCVER_SEED="$(_tw_path_m "$PION_CACHE_DIR/ccver")"
    return 0
  fi
  [ -x "$PIONC" ] || return 0
  _tw_cs_dir="$TMP_DIR/ccver_seed"
  mkdir -p "$_tw_cs_dir/pkg/src" "$_tw_cs_dir/cas"
  printf '[package]\nname = "ccseed"\nversion = "0.1.0"\n[link]\nc_sources = ["s.c"]\n' > "$_tw_cs_dir/pkg/pion.toml"
  printf 'int ccseed_val(void) { return 1; }\n' > "$_tw_cs_dir/pkg/s.c"
  printf 'extern "C" fn ccseed_val() -> Int = "ccseed_val"\npub fn main() -> Int { unsafe { ccseed_val() } }\n' > "$_tw_cs_dir/pkg/src/main.pion"
  _tw_cs_cas_m="$(_tw_path_m "$_tw_cs_dir/cas")"
  _tw_cs_bin_m="$(_tw_path_m "$_tw_cs_dir/bin.exe")"
  _tw_cs_pkg_m="$(_tw_path_m "$_tw_cs_dir/pkg")"
  if PION_CACHE_DIR="$_tw_cs_cas_m" "$PIONC" build -o "$_tw_cs_bin_m" "$_tw_cs_pkg_m" >/dev/null 2>&1 && _tw_ccver_nonempty "$_tw_cs_dir/cas/ccver"; then
    export PION_E2E_CCVER_SEED="$_tw_cs_cas_m/ccver"
  fi
  rm -rf "$_tw_cs_dir/pkg" "$_tw_cs_dir/bin.exe"
}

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
export PION_JOBS=2
# Wave 0: the steps that need none of the MSYS2 packages the CI job installs in
# the background (gcc, openssl, gzip, diffutils; only Python, the MSYS2 base
# shell tools, LLVM clang + MSVC, out/pionc_win.exe and out/qbe.exe), started
# before that install is joined below so they overlap it. When pacman is already
# done, skip starting shorter Wave 0 tasks early so global LPT ordering keeps
# the longest tasks on the first slots.
PIONC_W="$(cygpath -w "$PIONC")"
# The cold MSVC build on its own CAS (longest Wave 0 step).
bg_queue_task msvc_cstub "WIN_CSTUB_PAR MSVC" python3 -S "$ROOT_DIR/scripts/test-windows-msvc-cstub.py" \
  "$TMP_DIR" "$ROOT_DIR" "$PIONC" "$PION_QBE"
WAVE0_REST_STARTED=0
if [ -n "${PION_WAIT_PACMAN_DIR:-}" ] && [ ! -f "$PION_WAIT_PACMAN_DIR/pacman.rc" ]; then
  WAVE0_REST_STARTED=1
  cli_check_one cli_docs_wasm diag_wasm_size/check.py
fi
seg_mark "[5/5] start Wave 0"
# CI (ci.yml) installs gcc, openssl, gzip and diffutils in the background: join it
# here, failing closed (cleanup then stops Wave 0); every step below may need them.
if [ -n "${PION_WAIT_PACMAN_DIR:-}" ]; then
  sh "$ROOT_DIR/scripts/ci-join-pacman.sh" "$PION_WAIT_PACMAN_DIR" "after Wave 0 start"
  seg_mark "[5/5] join background pacman"
fi
_tw_ensure_ccver_seed
# Stress loops (std/os, std/term, std/proc, std/thread) only on a pull request
# or MQ run whose diff/branch names the package: scripts/e2e-stress-env.sh.
. "$ROOT_DIR/scripts/e2e-stress-env.sh"
pion_e2e_stress_env
# One stderr line per std/proc child_communicate test with its wall time.
PION_PROC_TEST_TIMING=1; export PION_PROC_TEST_TIMING

# Former foreground smoke/regression suites run as independent queue tasks so
# the bounded LPT pool keeps the 4 vCPUs busy without starving them.
cat > "$TMP_DIR/fg_p27.sh" <<'EOF'
set -eu
PIONC="$1"; ROOT_DIR="$2"; TMP_DIR="$3"
P27A_OUT="$("$PIONC" run "$ROOT_DIR/tests/e2e/p27a_ergonomics_bug4.pion" | tr -d '\r')"
echo "pionc_win run p27a_ergonomics_bug4 -> $P27A_OUT"
if [ "$P27A_OUT" != "p27a_ergonomics_bug4 ok" ]; then
  echo "FAIL: p27a_ergonomics_bug4 output mismatch: '$P27A_OUT'" >&2
  exit 1
fi
PROC_U8_OUT="$(PION_PROC_UTF8_DIR="$TMP_DIR" "$PIONC" run "$ROOT_DIR/tests/e2e/proc_utf8_io.pion" | tr -d '\r')"
echo "pionc_win run proc_utf8_io -> $PROC_U8_OUT"
if [ "$PROC_U8_OUT" != "proc_utf8_io ok" ]; then
  echo "FAIL: proc_utf8_io output mismatch: '$PROC_U8_OUT'" >&2
  exit 1
fi
sh "$ROOT_DIR/tests/e2e/p27c2_float_uint_fixedarray/run_e2e.sh" "$PIONC"
EOF

cat > "$TMP_DIR/fg_junc.sh" <<'EOF'
set -eu
PIONC="$1"; TMP_DIR="$2"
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
trap 'MSYS_NO_PATHCONV=1 cmd /c rmdir "$JUNC_LINK_WIN" >/dev/null 2>&1 || true' EXIT
JUNC_ERR="$TMP_DIR/junc_err.txt"
if "$PIONC" build --target wasm32 -o "$JUNC_LINK_WIN\\out.mjs" --emit-web-rt="$JUNC_REAL_WIN\\out.mjs" "$JUNC_BASE/main.pion" 2>"$JUNC_ERR"; then
  echo "FAIL: Windows junction existing-file collision should fail" >&2
  exit 1
fi
grep -qi 'collides' "$JUNC_ERR" || { echo "FAIL: Windows junction existing-file error missing 'collides': $(cat "$JUNC_ERR")" >&2; exit 1; }
if [ "$(cat "$JUNC_REAL/out.mjs" | tr -d '\r')" != "SENTINEL_WIN_MJS" ]; then
  echo "FAIL: Windows junction collision overwrote real/out.mjs" >&2
  exit 1
fi
if "$PIONC" build --target wasm32 -o "$JUNC_LINK_WIN\\new.mjs" --emit-web-rt="$JUNC_REAL_WIN\\new.mjs" "$JUNC_BASE/main.pion" 2>"$JUNC_ERR"; then
  echo "FAIL: Windows junction non-existent-file collision should fail" >&2
  exit 1
fi
grep -qi 'collides' "$JUNC_ERR" || { echo "FAIL: Windows junction non-existent-file error missing 'collides': $(cat "$JUNC_ERR")" >&2; exit 1; }
if [ -e "$JUNC_REAL/new.mjs" ]; then
  echo "FAIL: Windows junction collision created real/new.mjs" >&2
  exit 1
fi
# Relative path (out.mjs vs C:\...\out.mjs) and drive-root path (\...\out.mjs vs C:\...\out.mjs) collisions
if (cd "$JUNC_REAL" && "$PIONC" build --target wasm32 -o "out.mjs" --emit-web-rt="$JUNC_REAL_WIN\\out.mjs" "$JUNC_BASE/main.pion" 2>"$JUNC_ERR"); then
  echo "FAIL: Windows relative-vs-abs collision should fail" >&2
  exit 1
fi
grep -qi 'collides' "$JUNC_ERR" || { echo "FAIL: Windows relative-vs-abs error missing 'collides': $(cat "$JUNC_ERR")" >&2; exit 1; }
if [ "$(cat "$JUNC_REAL/out.mjs" | tr -d '\r')" != "SENTINEL_WIN_MJS" ]; then
  echo "FAIL: Windows relative-vs-abs collision overwrote real/out.mjs" >&2
  exit 1
fi
JUNC_DRV_ROOT_WIN="${JUNC_REAL_WIN#?:}"
if (cd "$JUNC_REAL" && MSYS_NO_PATHCONV=1 "$PIONC" build --target wasm32 -o "${JUNC_DRV_ROOT_WIN}\\new.mjs" --emit-web-rt="$JUNC_REAL_WIN\\new.mjs" "$JUNC_BASE/main.pion" 2>"$JUNC_ERR"); then
  echo "FAIL: Windows drive-root-vs-abs collision should fail" >&2
  exit 1
fi
grep -qi 'collides' "$JUNC_ERR" || { echo "FAIL: Windows drive-root-vs-abs error missing 'collides': $(cat "$JUNC_ERR")" >&2; exit 1; }
if [ -e "$JUNC_REAL/new.mjs" ]; then
  echo "FAIL: Windows drive-root-vs-abs collision created real/new.mjs" >&2
  exit 1
fi
echo "[PASS] Windows directory junction, relative & drive-root --emit-web-rt collision guards verified"

# Windows directory junction, case-insensitivity, relative/.. & .exe overlap guards for `pionc test --no-run -o`
T_CAS="$TMP_DIR/cas_fg_junc_test"
mkdir -p "$JUNC_REAL/t_pkg/src" "$T_CAS"
cat > "$JUNC_REAL/t_pkg/pion.toml" <<'TOML'
[package]
name = "t_pkg"
version = "0.1.0"
TOML
printf 'pub fn v() -> Int { 7 }\n' > "$JUNC_REAL/t_pkg/src/lib.pion"
printf 'test "ok" { debug_assert(v() == 7, "ok") }\n' > "$JUNC_REAL/t_pkg/t_test.pion"
T_TEST_ORIG="$(cat "$JUNC_REAL/t_pkg/t_test.pion" | tr -d '\r')"
if PION_CACHE_DIR="$T_CAS" "$PIONC" test --no-run -o "$JUNC_LINK_WIN\\t_pkg\\t_test.pion" --json "$JUNC_REAL_WIN\\t_pkg" >"$JUNC_ERR" 2>&1; then
  echo "FAIL: Windows test --no-run -o junction overlap should fail" >&2
  exit 1
fi
grep -qi 'overlaps input' "$JUNC_ERR" || { echo "FAIL: Windows junction test overlap missing message: $(cat "$JUNC_ERR")" >&2; exit 1; }
if PION_CACHE_DIR="$T_CAS" "$PIONC" test --no-run -o "$JUNC_REAL_WIN\\t_pkg\\T_TEST.PION" --json "$JUNC_REAL_WIN\\t_pkg" >"$JUNC_ERR" 2>&1; then
  echo "FAIL: Windows test --no-run -o case-insensitive overlap should fail" >&2
  exit 1
fi
grep -qi 'overlaps input' "$JUNC_ERR" || { echo "FAIL: Windows case test overlap missing message: $(cat "$JUNC_ERR")" >&2; exit 1; }
if (cd "$JUNC_REAL/t_pkg" && PION_CACHE_DIR="$T_CAS" "$PIONC" test --no-run -o "src\\..\\t_test.pion" --json "." >"$JUNC_ERR" 2>&1); then
  echo "FAIL: Windows test --no-run -o relative/.. overlap should fail" >&2
  exit 1
fi
grep -qi 'overlaps input' "$JUNC_ERR" || { echo "FAIL: Windows rel/.. test overlap missing message: $(cat "$JUNC_ERR")" >&2; exit 1; }
mkdir -p "$JUNC_REAL/t_exe_pkg/src"
cat > "$JUNC_REAL/t_exe_pkg/pion.toml" <<'TOML'
[package]
name = "t_exe_pkg"
version = "0.1.0"

[link.test]
objects = ["outbin.exe"]
TOML
printf 'pub fn e() -> Int { 1 }\n' > "$JUNC_REAL/t_exe_pkg/src/lib.pion"
printf 'test "e" { debug_assert(e() == 1, "e") }\n' > "$JUNC_REAL/t_exe_pkg/e_test.pion"
printf 'EXE_SENTINEL\n' > "$JUNC_REAL/t_exe_pkg/outbin.exe"
if PION_CACHE_DIR="$T_CAS" "$PIONC" test --no-run -o "$JUNC_REAL_WIN\\t_exe_pkg\\outbin" --json "$JUNC_REAL_WIN\\t_exe_pkg" >"$JUNC_ERR" 2>&1; then
  echo "FAIL: Windows test --no-run -o bare name colliding with .exe input should fail" >&2
  exit 1
fi
grep -qi 'overlaps input' "$JUNC_ERR" || { echo "FAIL: Windows .exe test overlap missing message: $(cat "$JUNC_ERR")" >&2; exit 1; }
[ "$(cat "$JUNC_REAL/t_pkg/t_test.pion" | tr -d '\r')" = "$T_TEST_ORIG" ] || { echo "FAIL: Windows overlap modified t_test.pion" >&2; exit 1; }
[ "$(cat "$JUNC_REAL/t_exe_pkg/outbin.exe" | tr -d '\r')" = "EXE_SENTINEL" ] || { echo "FAIL: Windows overlap modified outbin.exe" >&2; exit 1; }
PION_CACHE_DIR="$T_CAS" "$PIONC" test --no-run -o "$JUNC_REAL_WIN\\t_pkg\\ok_out" --json "$JUNC_REAL_WIN\\t_pkg" >"$TMP_DIR/fg_junc_ok.json"
echo "[PASS] Windows directory junction, case-insensitive, relative/.. & .exe test --no-run -o collision guards verified"
EOF

cat > "$TMP_DIR/fg_winpar.sh" <<'EOF'
set -eu
PIONC="$1"; TMP_DIR="$2"
# Lightweight Windows parallel workspace build smoke test (exercises CreateProcessW / WaitForMultipleObjects)
WIN_PAR_WS="$TMP_DIR/win_par_ws"
mkdir -p "$WIN_PAR_WS/lib_a/src" "$WIN_PAR_WS/lib_b/src" "$WIN_PAR_WS/app/src"
cat <<'TOML' > "$WIN_PAR_WS/lib_a/pion.toml"
[package]
name = "lib_a"
version = "0.1.0"
TOML
cat <<'PION' > "$WIN_PAR_WS/lib_a/src/lib.pion"
pub fn val_a() -> Int { 19 }
PION
cat <<'TOML' > "$WIN_PAR_WS/lib_b/pion.toml"
[package]
name = "lib_b"
version = "0.1.0"
TOML
cat <<'PION' > "$WIN_PAR_WS/lib_b/src/lib.pion"
pub fn val_b() -> Int { 23 }
PION
cat <<'TOML' > "$WIN_PAR_WS/app/pion.toml"
[package]
name = "win_par_app"
version = "0.1.0"

[dependencies]
lib_a = { path = "../lib_a" }
lib_b = { path = "../lib_b" }
TOML
cat <<'PION' > "$WIN_PAR_WS/app/src/main.pion"
import "lib_a"
import "lib_b"

pub fn main(w : World) -> Int {
  let v = lib_a::val_a() + lib_b::val_b()
  io_println(w, "winpar=" + v.to_string())
  0
}
PION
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
EOF

cat > "$TMP_DIR/fg_git.sh" <<'EOF'
set -eu
PIONC="$1"; TMP_DIR="$2"
# Regression for issues #266 and #268: locked git dependency resolution on Windows
# must work WITHOUT MSYS=noglob in the caller environment (direct `git` invocation,
# no MSYS `env.exe` brace-globbing `<rev>^{commit}`), and checkout read-only marking
# must use native file APIs (zero System32 `find.exe` error noise, files genuinely RO).
WIN_GIT_DIR="$TMP_DIR/win_git_dep"
WIN_GIT_REPO="$WIN_GIT_DIR/repo"
WIN_GIT_APP="$WIN_GIT_DIR/app"
WIN_GIT_CAS="$WIN_GIT_DIR/cas"
mkdir -p "$WIN_GIT_REPO/src" "$WIN_GIT_APP/src" "$WIN_GIT_CAS"
cat > "$WIN_GIT_REPO/pion.toml" <<'TOML'
[package]
name = "win_gdep"
version = "0.1.0"
TOML
cat > "$WIN_GIT_REPO/src/lib.pion" <<'PION'
pub fn answer() -> Int { 77 }
PION
cat > "$WIN_GIT_REPO/win_gdep_test.pion" <<'PION'
test "ext_only" { debug_assert(answer() == 77, "ext") }
PION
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
cat > "$WIN_GIT_APP/pion.toml" <<TOML
[package]
name = "win_gapp"
version = "0.1.0"

[dependencies]
win_gdep = { git = "$WIN_GIT_URL", rev = "$WIN_GIT_REV" }
TOML
cat > "$WIN_GIT_APP/src/main.pion" <<'PION'
import "win_gdep"
pub fn main(world : World) -> Int {
  io_println(world, "wingit=" + win_gdep::answer().to_string())
  0
}
PION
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
cat > "$WIN_GIT_APP/win_gapp_test.pion" <<'PION'
test "win_gapp_ok" { debug_assert(1 + 1 == 2, "ok") }
PION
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
cat > "$WIN_NAT_WS/m/pion.toml" <<TOML
[package]
name = "win_nat"
version = "0.1.0"

[dependencies]
win_gdep = { git = "$WIN_GIT_URL", rev = "$WIN_NAT_REV" }
TOML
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
cat > "$WIN_MEMBER/pion.lock" <<EOF2
version = 1

[[package]]
name = "win_gdep"
git = "$WIN_GIT_URL"
ref = "rev:$WIN_GIT_REV"
rev = "$WIN_GIT_REV"
subdir = "alias"
EOF2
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
EOF

# Enqueue all Wave 1 / Wave 2 / former-foreground / benchmark steps in LPT order
# (measured slow-SKU CPU and critical-path length first). Serial chains (std_rest:
# std/cmdtest + std/fs; os: std/os + std/proc + std/term; cli_cache) are split
# into independent tasks sharing the gate CAS ($PION_CACHE_DIR) where safe.
HAS_STD_FS=0; HAS_STD_CMDTEST=0; HAS_STD_JSON=0; HAS_STD_THREAD=0; STD_E2E_EXTRA=""
for _p in $STD_E2E_REST; do
  case "$_p" in
    std/fs) HAS_STD_FS=1 ;;
    std/cmdtest) HAS_STD_CMDTEST=1 ;;
    std/json) HAS_STD_JSON=1 ;;
    std/thread) HAS_STD_THREAD=1 ;;
    *) STD_E2E_EXTRA="$STD_E2E_EXTRA $_p" ;;
  esac
done
HAVE_OPENSSL_PY=0
command -v openssl >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1 && HAVE_OPENSSL_PY=1

if [ "$MODE" = full ]; then
  enqueue_win_arch_indep_tests normal
fi

# shellcheck disable=SC2086
bg_queue_task std_unit "std unit tests" sh "$ROOT_DIR/scripts/test-windows-std.sh" "$PIONC" "$ROOT_DIR" \
  "$TMP_DIR/std_unit.txt" $STD_UNIT
[ "$HAS_STD_FS" = 1 ] && bg_queue_task std_fs "std e2e (std/fs)" sh "$ROOT_DIR/std/fs/e2e/run_e2e.sh" "$PIONC"
bg_queue_task core_test "compiler unit tests" env PION_CACHE_DIR="$TMP_DIR/cas_core" \
  sh "$ROOT_DIR/scripts/core-test.sh" "$PIONC"
bg_queue_task prebuilt "tests/e2e/prebuilt/run_e2e.sh" env CC="$CC" sh "$ROOT_DIR/tests/e2e/prebuilt/run_e2e.sh" "$PIONC"
[ "$HAS_STD_JSON" = 1 ] && bg_queue_task std_json "std e2e (std/json)" sh "$ROOT_DIR/std/json/e2e/run_e2e.sh" "$PIONC"
bg_queue_task embed "tests/e2e/embed_build_info/run_e2e.sh" sh "$ROOT_DIR/tests/e2e/embed_build_info/run_e2e.sh" "$PIONC"
bg_queue_task p98 "tests/e2e/p98_section_gc/run_e2e.sh" sh "$ROOT_DIR/tests/e2e/p98_section_gc/run_e2e.sh" "$PIONC"
if [ "$HAVE_OPENSSL_PY" = 1 ]; then
  bg_queue_task fetch "std/fetch e2e" sh "$ROOT_DIR/std/fetch/e2e/run_e2e.sh" "$PIONC"
fi
if [ "$HAVE_OPENSSL_PY" = 1 ]; then
  bg_queue_task tls "std/tls e2e" sh "$ROOT_DIR/std/tls/e2e/run_e2e.sh" "$PIONC"
fi
bg_queue_task fg_git "Windows locked git dependency" sh "$TMP_DIR/fg_git.sh" "$PIONC" "$TMP_DIR"
bg_queue_task proc_unit "std/proc unit tests" sh -euc '
  _rc=0
  J="$("$1" test --json "$2/std/proc")" || _rc=$?
  echo "pionc_win test --json std/proc -> $J"
  [ "$_rc" -eq 0 ] || exit "$_rc"
  printf "%s" "$J" | grep -q "\"ok\":true"
  printf "%s" "$J" | grep -q "\"failed\":0"
' sh "$PIONC" "$ROOT_DIR"
mkdir -p "$TMP_DIR/p120_tmp"
if [ "${CI:-}" = "true" ] || [ "${CI:-}" = "1" ]; then
  bg_queue_task p120 "tests/e2e/p120_win64_xmm_callee_saved/run_e2e.sh" env TMPDIR="$TMP_DIR/p120_tmp" PION_REQUIRE_COFF=1 PION_REQUIRE_PE_LINK=1 \
    sh "$ROOT_DIR/tests/e2e/p120_win64_xmm_callee_saved/run_e2e.sh" "$PIONC"
else
  bg_queue_task p120 "tests/e2e/p120_win64_xmm_callee_saved/run_e2e.sh" env TMPDIR="$TMP_DIR/p120_tmp" \
    sh "$ROOT_DIR/tests/e2e/p120_win64_xmm_callee_saved/run_e2e.sh" "$PIONC"
fi
[ "$HAS_STD_CMDTEST" = 1 ] && bg_queue_task std_cmdtest "std e2e (std/cmdtest)" sh "$ROOT_DIR/std/cmdtest/e2e/run_e2e.sh" "$PIONC"
[ "$HAS_STD_THREAD" = 1 ] && bg_queue_task std_thread "std e2e (std/thread)" sh "$ROOT_DIR/std/thread/e2e/run_e2e.sh" "$PIONC"
bg_queue_task dial_unit "std/dial unit tests" sh -euc '
  _rc=0
  J="$("$1" test --json "$2/std/dial")" || _rc=$?
  echo "pionc_win test --json std/dial -> $J"
  [ "$_rc" -eq 0 ] || exit "$_rc"
  printf "%s" "$J" | grep -q "\"ok\":true"
  printf "%s" "$J" | grep -q "\"failed\":0"
' sh "$PIONC" "$ROOT_DIR"
bg_queue_task link_test "tests/e2e/p_link_test_section/run_e2e.sh" sh "$ROOT_DIR/tests/e2e/p_link_test_section/run_e2e.sh" "$PIONC"
bg_queue_task cstub "Windows cstub CAS + parallel cstub CAS (MinGW)" \
  sh "$ROOT_DIR/scripts/test-windows-cstub.sh" "$PIONC" "$TMP_DIR/cstub"
bg_queue_task std_os "std/os e2e" sh "$ROOT_DIR/std/os/e2e/run_e2e.sh" "$PIONC"
if [ "$HAVE_OPENSSL_PY" = 1 ]; then
  bg_queue_task tls_verify "std/tls verify e2e" sh "$ROOT_DIR/std/tls/e2e/run_verify_e2e.sh" "$PIONC"
fi
bg_queue_task std_proc "std/proc e2e" sh "$ROOT_DIR/std/proc/e2e/run_e2e.sh" "$PIONC"
bg_queue_task bench "V1 benchmark checksums" env PIONC="$PIONC" ROOT_DIR="$ROOT_DIR" sh -eu -c '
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
bg_queue_task mgo_win "tests/e2e/mut_global_mt_owned/run_windows.sh" env CC="$CC" \
  sh "$ROOT_DIR/tests/e2e/mut_global_mt_owned/run_windows.sh" "$PIONC"
bg_queue_task std_term "std/term e2e" sh "$ROOT_DIR/std/term/e2e/run_e2e.sh" "$PIONC"
[ "$WAVE0_REST_STARTED" = 1 ] || cli_check_one cli_docs_wasm diag_wasm_size/check.py
bg_queue_task fg_junc "Windows junction collision guards" sh "$TMP_DIR/fg_junc.sh" "$PIONC" "$TMP_DIR"
bg_queue_task fg_winpar "Windows multi-package parallel build" sh "$TMP_DIR/fg_winpar.sh" "$PIONC" "$TMP_DIR"
if [ "$WIN_QBE_T" = amd64_win ]; then
  bg_queue_task rc_incremental "Windows RC incremental link" sh "$ROOT_DIR/tests/e2e/wave_l1a_soundness/rc_incremental.sh" "$PIONC"
fi
bg_queue_task fg_p27 "p27a + proc_utf8_io + p27c2" sh "$TMP_DIR/fg_p27.sh" "$PIONC" "$ROOT_DIR" "$TMP_DIR"
cli_check_one cli_cas_gc cas_orphan_gc_and_quota/run_windows_e2e.py
cli_check_one cli_cache_pack cache_pack_ci_and_key/run_e2e.py
for _p in $STD_E2E_EXTRA; do
  _id="std_e2e_${_p#std/}"
  bg_queue_task "$_id" "std e2e ($_p)" sh "$ROOT_DIR/$_p/e2e/run_e2e.sh" "$PIONC"
done
seg_mark "[5/5] queued all background steps (max_bg=$PION_WIN_MAX_BG, jobs=$PION_JOBS)"

FP_ASM_WAS_RUNNING=0
if bg_task_running fp_asm; then FP_ASM_WAS_RUNNING=1; fi
while [ -n "$BG_TASKS" ]; do
  bg_task_wait_any
done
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
