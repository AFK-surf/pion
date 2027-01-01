# Sourced by verify-all.sh / test-linux.sh / test-windows.sh / p98: overlapped
# background gate steps (do not source in a shell with `set -m`).
#
#   bg_start <log> <cmd...>   start <cmd> with output in <log>; its pid is $BG_PID
#   bg_kill <pid>...          stop steps that are still running (empty pid: none)
#   bg_join <pid> <log>       wait for a step, print its log, return its status
#
# Every argument reaches <cmd> byte for byte on every platform, newlines and
# empty strings included, or the step fails (scripts/test-bg-tasks.sh, case 4).
#
# Top-level callers start each step in its own session (via `setsid`, or
# `python3` `os.setsid()` on macOS) and export PION_BG_INHERIT_PG=1 to the
# child. Nested bg_start calls inside an already-isolated session (e.g. p98
# inside run-e2e-parallel.sh or test-linux.sh) stay in that session so an outer
# process-group cancellation (SIGTERM/SIGKILL to -pgid) reaps every descendant.
# On Windows (MSYS2/Cygwin), each bg_start runs inside a Win32 Job Object with
# JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE (nested jobs are native on Win8+), so both
# normal/failed exit and outer cancellation reap every native descendant even
# after the wrapper exits.
# Keep one platform decision for start, cancellation and join. On MSYS2
# even a uname subprocess can stall behind the active compiler jobs.
_bg_system="$(uname -s 2>/dev/null || true)"

_bg_start_win_job() {
  _bg_wlog="$1"
  shift
  _bg_py='
import ctypes, ctypes.wintypes as w, msvcrt, os, shlex, shutil, subprocess, sys, time

if sys.platform != "win32":
    sys.stderr.write("FAIL: bg-lib requires native Win32 Python for Windows Job Object isolation (got %s)\n" % sys.platform)
    sys.exit(97)

class _BASIC(ctypes.Structure):
    _fields_ = [
        ("PerProcessUserTimeLimit", ctypes.c_longlong),
        ("PerJobUserTimeLimit", ctypes.c_longlong),
        ("LimitFlags", w.DWORD),
        ("MinimumWorkingSetSize", ctypes.c_size_t),
        ("MaximumWorkingSetSize", ctypes.c_size_t),
        ("ActiveProcessLimit", w.DWORD),
        ("Affinity", ctypes.c_size_t),
        ("PriorityClass", w.DWORD),
        ("SchedulingClass", w.DWORD),
    ]

class _IO(ctypes.Structure):
    _fields_ = [
        ("ReadOperationCount", ctypes.c_ulonglong),
        ("WriteOperationCount", ctypes.c_ulonglong),
        ("OtherOperationCount", ctypes.c_ulonglong),
        ("ReadTransferCount", ctypes.c_ulonglong),
        ("WriteTransferCount", ctypes.c_ulonglong),
        ("OtherTransferCount", ctypes.c_ulonglong),
    ]

class _EXT(ctypes.Structure):
    _fields_ = [
        ("BasicLimitInformation", _BASIC),
        ("IoInfo", _IO),
        ("ProcessMemoryLimit", ctypes.c_size_t),
        ("JobMemoryLimit", ctypes.c_size_t),
        ("PeakProcessMemoryUsed", ctypes.c_size_t),
        ("PeakJobMemoryUsed", ctypes.c_size_t),
    ]

class _ACCT(ctypes.Structure):
    _fields_ = [
        ("TotalUserTime", ctypes.c_longlong),
        ("TotalKernelTime", ctypes.c_longlong),
        ("ThisPeriodTotalUserTime", ctypes.c_longlong),
        ("ThisPeriodTotalKernelTime", ctypes.c_longlong),
        ("TotalPageFaultCount", w.DWORD),
        ("TotalProcesses", w.DWORD),
        ("ActiveProcesses", w.DWORD),
        ("TotalTerminatedProcesses", w.DWORD),
    ]

class _STARTUPINFOW(ctypes.Structure):
    _fields_ = [
        ("cb", w.DWORD),
        ("lpReserved", w.LPWSTR),
        ("lpDesktop", w.LPWSTR),
        ("lpTitle", w.LPWSTR),
        ("dwX", w.DWORD),
        ("dwY", w.DWORD),
        ("dwXSize", w.DWORD),
        ("dwYSize", w.DWORD),
        ("dwXCountChars", w.DWORD),
        ("dwYCountChars", w.DWORD),
        ("dwFillAttribute", w.DWORD),
        ("dwFlags", w.DWORD),
        ("wShowWindow", w.WORD),
        ("cbReserved2", w.WORD),
        ("lpReserved2", ctypes.c_void_p),
        ("hStdInput", w.HANDLE),
        ("hStdOutput", w.HANDLE),
        ("hStdError", w.HANDLE),
    ]

class _PROCESS_INFORMATION(ctypes.Structure):
    _fields_ = [
        ("hProcess", w.HANDLE),
        ("hThread", w.HANDLE),
        ("dwProcessId", w.DWORD),
        ("dwThreadId", w.DWORD),
    ]

k32 = ctypes.WinDLL("kernel32", use_last_error=True)
k32.CreateJobObjectW.argtypes = [w.LPVOID, w.LPCWSTR]
k32.CreateJobObjectW.restype = w.HANDLE
k32.SetInformationJobObject.argtypes = [w.HANDLE, ctypes.c_int, w.LPVOID, w.DWORD]
k32.SetInformationJobObject.restype = w.BOOL
k32.AssignProcessToJobObject.argtypes = [w.HANDLE, w.HANDLE]
k32.AssignProcessToJobObject.restype = w.BOOL
k32.TerminateJobObject.argtypes = [w.HANDLE, w.UINT]
k32.TerminateJobObject.restype = w.BOOL
k32.QueryInformationJobObject.argtypes = [w.HANDLE, ctypes.c_int, w.LPVOID, w.DWORD, ctypes.POINTER(w.DWORD)]
k32.QueryInformationJobObject.restype = w.BOOL
k32.GetCurrentProcess.argtypes = []
k32.GetCurrentProcess.restype = w.HANDLE
k32.DuplicateHandle.argtypes = [w.HANDLE, w.HANDLE, w.HANDLE, ctypes.POINTER(w.HANDLE), w.DWORD, w.BOOL, w.DWORD]
k32.DuplicateHandle.restype = w.BOOL
k32.CreateProcessW.argtypes = [
    w.LPCWSTR, w.LPWSTR, w.LPVOID, w.LPVOID, w.BOOL, w.DWORD, w.LPVOID, w.LPCWSTR,
    ctypes.POINTER(_STARTUPINFOW), ctypes.POINTER(_PROCESS_INFORMATION),
]
k32.CreateProcessW.restype = w.BOOL
k32.ResumeThread.argtypes = [w.HANDLE]
k32.ResumeThread.restype = w.DWORD
k32.WaitForSingleObject.argtypes = [w.HANDLE, w.DWORD]
k32.WaitForSingleObject.restype = w.DWORD
k32.GetExitCodeProcess.argtypes = [w.HANDLE, ctypes.POINTER(w.DWORD)]
k32.GetExitCodeProcess.restype = w.BOOL
k32.TerminateProcess.argtypes = [w.HANDLE, w.UINT]
k32.TerminateProcess.restype = w.BOOL
k32.CloseHandle.argtypes = [w.HANDLE]
k32.CloseHandle.restype = w.BOOL

child_env = dict(os.environ)
orig_npc = child_env.pop("_PION_BG_ORIG_NPC", None)
if orig_npc is None:
    child_env.pop("MSYS_NO_PATHCONV", None)
else:
    child_env["MSYS_NO_PATHCONV"] = orig_npc

# The step runs under MSYS2 sh with its arguments passed as one shell-quoted
# variable, never on the command line: a program started by a native process
# splits that line itself, and MSYS2 also splits at newlines, expands globs and
# drops backslashes, while list2cmdline quotes only for spaces and tabs. A list
# with one item per line arrived as its first item, the rest as further arguments.
# Windows holds 32767 characters in a variable: a longer list fails the step.
# Create it suspended directly from this process and assign it to the job before
# resuming, eliminating the extra Python child.
cmd = sys.argv[1:]
sh = shutil.which("sh")
if sh:
    run = "eval " + chr(34) + "set -- $_PION_BG_ARGV" + chr(34) + "; unset _PION_BG_ARGV; exec " + chr(34) + "$@" + chr(34)
    argv = shlex.join(cmd)
    if len(argv) > 32000:
        sys.exit("FAIL: bg-lib: %d characters of arguments, at most 32000 on Windows: pass a file" % len(argv))
    child_env["_PION_BG_ARGV"] = argv
    app = sh
    cmd_line = subprocess.list2cmdline([sh, "-c", run, "bg"])
else:
    exe = shutil.which(cmd[0]) or cmd[0]
    app = exe
    cmd_line = subprocess.list2cmdline([exe] + cmd[1:])

job = k32.CreateJobObjectW(None, None)
if not job:
    err = ctypes.get_last_error()
    sys.stderr.write("FAIL: bg-lib CreateJobObjectW failed (winerr=%d)\n" % err)
    sys.exit(97)
ext = _EXT()
ext.BasicLimitInformation.LimitFlags = 0x2000
# PION_BG_PRIORITY=below_normal: the whole step (every process in its job) runs
# at BELOW_NORMAL_PRIORITY_CLASS, so the critical-path foreground work of a gate gets
# the CPUs first and this step fills the idle time.
if child_env.pop("PION_BG_PRIORITY", "") == "below_normal":
    ext.BasicLimitInformation.LimitFlags |= 0x20
    ext.BasicLimitInformation.PriorityClass = 0x4000
if not k32.SetInformationJobObject(job, 9, ctypes.byref(ext), ctypes.sizeof(ext)):
    err = ctypes.get_last_error()
    k32.CloseHandle(job)
    sys.stderr.write("FAIL: bg-lib SetInformationJobObject failed (winerr=%d)\n" % err)
    sys.exit(97)

cur_proc = k32.GetCurrentProcess()
def dup_inherit(fd):
    dst = w.HANDLE()
    src = w.HANDLE(msvcrt.get_osfhandle(fd))
    if not k32.DuplicateHandle(cur_proc, src, cur_proc, ctypes.byref(dst), 0, True, 0x2):
        raise OSError(ctypes.get_last_error(), "DuplicateHandle failed")
    return dst

fd_null = -1
dups = []
pi = _PROCESS_INFORMATION()
try:
    fd_null = os.open(os.devnull, os.O_RDONLY)
    h_in = dup_inherit(fd_null); dups.append(h_in)
    h_out = dup_inherit(1); dups.append(h_out)
    h_err = dup_inherit(2); dups.append(h_err)
    si = _STARTUPINFOW()
    si.cb = ctypes.sizeof(_STARTUPINFOW)
    si.dwFlags = 0x100
    si.hStdInput = h_in
    si.hStdOutput = h_out
    si.hStdError = h_err
    env_items = sorted(child_env.items(), key=lambda kv: kv[0].upper())
    env_buf = ctypes.create_unicode_buffer("\0".join("%s=%s" % (k, v) for k, v in env_items) + "\0\0")
    cmd_buf = ctypes.create_unicode_buffer(cmd_line)
    # CREATE_SUSPENDED (0x4) | CREATE_UNICODE_ENVIRONMENT (0x400)
    ok = k32.CreateProcessW(
        app, cmd_buf, None, None, True, 0x404, ctypes.cast(env_buf, w.LPVOID), None,
        ctypes.byref(si), ctypes.byref(pi),
    )
    if not ok:
        err = ctypes.get_last_error()
        sys.stderr.write("FAIL: bg-lib CreateProcessW failed (winerr=%d)\n" % err)
        sys.exit(97)
finally:
    for h in dups:
        k32.CloseHandle(h)
    if fd_null >= 0:
        os.close(fd_null)
    if not pi.hProcess:
        k32.CloseHandle(job)

if not k32.AssignProcessToJobObject(job, pi.hProcess):
    err = ctypes.get_last_error()
    k32.TerminateProcess(pi.hProcess, 1)
    k32.WaitForSingleObject(pi.hProcess, 2000)
    k32.CloseHandle(pi.hThread)
    k32.CloseHandle(pi.hProcess)
    k32.CloseHandle(job)
    sys.stderr.write("FAIL: bg-lib AssignProcessToJobObject failed (winerr=%d)\n" % err)
    sys.exit(97)
if k32.ResumeThread(pi.hThread) == 0xFFFFFFFF:
    err = ctypes.get_last_error()
    k32.TerminateProcess(pi.hProcess, 1)
    k32.WaitForSingleObject(pi.hProcess, 2000)
    k32.CloseHandle(pi.hThread)
    k32.CloseHandle(pi.hProcess)
    k32.CloseHandle(job)
    sys.stderr.write("FAIL: bg-lib ResumeThread failed (winerr=%d)\n" % err)
    sys.exit(97)
k32.CloseHandle(pi.hThread)
k32.WaitForSingleObject(pi.hProcess, 0xFFFFFFFF)
rc_dw = w.DWORD(1)
if not k32.GetExitCodeProcess(pi.hProcess, ctypes.byref(rc_dw)):
    rc_dw.value = 1
k32.CloseHandle(pi.hProcess)
rc = rc_dw.value
acct = _ACCT()
queried = bool(k32.QueryInformationJobObject(job, 1, ctypes.byref(acct), ctypes.sizeof(acct), None))
# Windows can signal pi.hProcess before Job Object ActiveProcesses drops to 0.
if queried and acct.ActiveProcesses > 0:
    grace = time.monotonic() + 0.25
    while acct.ActiveProcesses > 0 and time.monotonic() < grace:
        time.sleep(0.01)
        queried = bool(k32.QueryInformationJobObject(job, 1, ctypes.byref(acct), ctypes.sizeof(acct), None))
        if not queried:
            break
if queried:
    sys.stderr.write("[BG_CPU] user=%.1fs kernel=%.1fs processes=%d\n" % (
        acct.TotalUserTime / 1e7, acct.TotalKernelTime / 1e7, acct.TotalProcesses))
    if acct.ActiveProcesses > 0:
        sys.stderr.write("[WARN] bg-lib: reaping %d straggler Windows job process(es)\n" % acct.ActiveProcesses)
    sys.stderr.flush()
k32.TerminateJobObject(job, 1)
deadline = time.monotonic() + 2.0
while time.monotonic() < deadline:
    if not k32.QueryInformationJobObject(job, 1, ctypes.byref(acct), ctypes.sizeof(acct), None):
        break
    if acct.ActiveProcesses == 0:
        break
    time.sleep(0.02)
k32.CloseHandle(job)
sys.exit(rc)
'
  if [ "${MSYS_NO_PATHCONV+x}" = "x" ]; then
    _PION_BG_ORIG_NPC="$MSYS_NO_PATHCONV" MSYS_NO_PATHCONV=1 python3 -S -c "$_bg_py" "$@" > "$_bg_wlog" 2>&1 &
  else
    MSYS_NO_PATHCONV=1 python3 -S -c "$_bg_py" "$@" > "$_bg_wlog" 2>&1 &
  fi
  BG_PID=$!
}

bg_start() {
  BG_LOG="$1"
  shift
  case "$_bg_system" in
    MINGW*|MSYS*|CYGWIN*)
      if command -v python3 >/dev/null 2>&1; then
        _bg_start_win_job "$BG_LOG" "$@"
        return 0
      fi
      ( echo "FAIL: bg-lib requires python3 on Windows for Job Object isolation" >&2; exit 97 ) > "$BG_LOG" 2>&1 &
      BG_PID=$!
      return 0
      ;;
  esac
  if [ "${PION_BG_INHERIT_PG:-0}" = "1" ]; then
    "$@" > "$BG_LOG" 2>&1 &
  elif command -v setsid >/dev/null 2>&1; then
    setsid env PION_BG_INHERIT_PG=1 "$@" > "$BG_LOG" 2>&1 &
  elif command -v python3 >/dev/null 2>&1; then
    python3 -S -c 'import os, sys; os.setsid(); os.environ["PION_BG_INHERIT_PG"] = "1"; os.execvp(sys.argv[1], sys.argv[1:])' "$@" > "$BG_LOG" 2>&1 &
  else
    env PION_BG_INHERIT_PG=1 "$@" > "$BG_LOG" 2>&1 &
  fi
  BG_PID=$!
}

_bg_descendants() {
  # Print all PIDs in the subtrees rooted at "$@" (roots included), exact PPID walk.
  # On POSIX where `ps -eo pid=,ppid=` is unavailable, still prints the roots.
  _ps_out="$(ps -eo pid=,ppid= 2>/dev/null || true)"
  if [ -z "$_ps_out" ]; then
    for _r in "$@"; do
      [ -n "$_r" ] && printf '%s\n' "$_r"
    done
    return 0
  fi
  printf '%s\n' "$_ps_out" | awk -v roots="$*" '
    BEGIN {
      n = split(roots, r, /[[:space:]]+/)
      for (i = 1; i <= n; i++) if (r[i] != "") want[r[i]] = 1
    }
    { pid[NR] = $1; ppid[NR] = $2 }
    END {
      changed = 1
      while (changed) {
        changed = 0
        for (i = 1; i <= NR; i++) {
          if ((ppid[i] in want) && !(pid[i] in want)) {
            want[pid[i]] = 1
            changed = 1
          }
        }
      }
      for (p in want) print p
    }
  '
}

_bg_kill_win_trees() {
  # MSYS2/Cygwin: `ps -eo` is unsupported; kill each root's entire Win32 process
  # tree via `/proc/<pid>/winpid` + `taskkill /F /T /PID`, plus POSIX fallback.
  for _p in "$@"; do
    if [ -r "/proc/$_p/winpid" ]; then
      _wpid="$(tr -d '\r\n ' < "/proc/$_p/winpid" 2>/dev/null || true)"
      if [ -n "$_wpid" ]; then
        MSYS_NO_PATHCONV=1 taskkill /F /T /PID "$_wpid" >/dev/null 2>&1 || true
      fi
    fi
    kill -KILL "$_p" 2>/dev/null || true
  done
}

bg_kill() {
  _bg_roots=""
  for BG_P in "$@"; do
    [ -n "$BG_P" ] || continue
    _bg_roots="${_bg_roots:+$_bg_roots }$BG_P"
  done
  [ -n "$_bg_roots" ] || return 0

  case "$_bg_system" in
    MINGW*|MSYS*|CYGWIN*)
      _bg_kill_win_trees $_bg_roots
      for BG_P in $_bg_roots; do
        wait "$BG_P" 2>/dev/null || true
      done
      return 0
      ;;
  esac

  if [ "${PION_BG_INHERIT_PG:-0}" = "1" ]; then
    # Running inside an outer-owned process group: signal all roots and their
    # exact descendant subtrees in parallel (never killpg our shared outer group).
    # Any already-reparented grandchild in the outer session is reaped by the
    # outer supervisor (run-e2e-parallel.sh or top-level bg_join/bg_kill).
    _bg_seen="$(_bg_descendants $_bg_roots)"
    for _p in $_bg_seen; do
      kill -TERM "$_p" 2>/dev/null || true
    done
    _bg_i=0
    while [ "$_bg_i" -lt 6 ]; do
      _bg_alive=0
      for _p in $_bg_seen; do
        if kill -0 "$_p" 2>/dev/null; then
          _bg_alive=1
          break
        fi
      done
      [ "$_bg_alive" -eq 0 ] && break
      sleep 0.05 2>/dev/null || sleep 1
      _bg_i=$((_bg_i + 1))
    done
    _bg_now="$(_bg_descendants $_bg_roots)"
    for _p in $_bg_seen $_bg_now; do
      kill -KILL "$_p" 2>/dev/null || true
    done
    for BG_P in $_bg_roots; do
      wait "$BG_P" 2>/dev/null || true
    done
    _bg_i=0
    while [ "$_bg_i" -lt 10 ]; do
      _bg_alive=0
      for _p in $_bg_seen $_bg_now; do
        if kill -0 "$_p" 2>/dev/null; then
          _bg_alive=1
          break
        fi
      done
      [ "$_bg_alive" -eq 0 ] && break
      sleep 0.05 2>/dev/null || sleep 1
      _bg_i=$((_bg_i + 1))
    done
    return 0
  fi

  # Top-level session owner: TERM all process groups in parallel first, then one
  # shared ~0.3s grace window, then parallel SIGKILL + wait + bounded confirm.
  for BG_P in $_bg_roots; do
    kill -TERM -"$BG_P" 2>/dev/null || kill -TERM "$BG_P" 2>/dev/null || true
  done
  _bg_i=0
  while [ "$_bg_i" -lt 6 ]; do
    _bg_alive=0
    for BG_P in $_bg_roots; do
      if kill -0 -"$BG_P" 2>/dev/null || kill -0 "$BG_P" 2>/dev/null; then
        _bg_alive=1
        break
      fi
    done
    [ "$_bg_alive" -eq 0 ] && break
    sleep 0.05 2>/dev/null || sleep 1
    _bg_i=$((_bg_i + 1))
  done
  for BG_P in $_bg_roots; do
    if kill -0 -"$BG_P" 2>/dev/null || kill -0 "$BG_P" 2>/dev/null; then
      kill -KILL -"$BG_P" 2>/dev/null || kill -KILL "$BG_P" 2>/dev/null || true
    fi
  done
  for BG_P in $_bg_roots; do
    wait "$BG_P" 2>/dev/null || true
  done
  _bg_i=0
  while [ "$_bg_i" -lt 10 ]; do
    _bg_alive=0
    for BG_P in $_bg_roots; do
      if kill -0 -"$BG_P" 2>/dev/null; then
        _bg_alive=1
        break
      fi
    done
    [ "$_bg_alive" -eq 0 ] && break
    sleep 0.05 2>/dev/null || sleep 1
    _bg_i=$((_bg_i + 1))
  done
}

bg_join() {
  BG_RC=0
  wait "$1" || BG_RC=$?
  # Reap any reparented stragglers still alive in this isolated session before
  # returning (0-ms no-op on the normal path when the group is already empty).
  if [ "${PION_BG_INHERIT_PG:-0}" != "1" ]; then
    case "$_bg_system" in
      MINGW*|MSYS*|CYGWIN*) ;;
      *)
        if kill -0 -"$1" 2>/dev/null; then
          echo "[WARN] bg_join: reaping straggler process(es) in pgid $1" >&2
          bg_kill "$1"
        fi
        ;;
    esac
  fi
  cat "$2"
  return "$BG_RC"
}

# Warm immutable compiler/linker probes (`ccver/`) once per gate run so
# core-test.sh and isolated E2E caches skip redundant cold `cc --version` /
# `-dumpmachine` / libSystem probes.
_pion_ccver_nonempty() {
  [ -n "${1:-}" ] && [ -d "$1" ] || return 1
  for _pcv_f in "$1"/*; do
    [ -f "$_pcv_f" ] && [ ! -L "$_pcv_f" ] && return 0
  done
  return 1
}

_pion_ccver_path_m() {
  case "$_bg_system" in
    MINGW*|MSYS*|CYGWIN*)
      if command -v cygpath >/dev/null 2>&1; then
        cygpath -m "$1"
        return 0
      fi
      ;;
  esac
  printf '%s' "$1"
}

# pion_ensure_ccver_seed <pionc> <seed_root> [fallback_ccver_dir] [build_path]
# Exports PION_E2E_CCVER_SEED when a non-empty ccver directory is found or built.
# Always returns 0 (warming is best-effort).
pion_ensure_ccver_seed() {
  _pcv_pionc="$1"
  _pcv_root="$2"
  _pcv_fallback="${3:-}"
  _pcv_path="${4:-}"
  [ -z "${TOOLCHAINS:-}" ] || return 0
  ! _pion_ccver_nonempty "${PION_E2E_CCVER_SEED:-}" || return 0
  if [ -n "${PION_CACHE_DIR:-}" ] && _pion_ccver_nonempty "$PION_CACHE_DIR/ccver"; then
    PION_E2E_CCVER_SEED="$(_pion_ccver_path_m "$PION_CACHE_DIR/ccver")"
    export PION_E2E_CCVER_SEED
    return 0
  fi
  if [ -n "$_pcv_fallback" ] && _pion_ccver_nonempty "$_pcv_fallback"; then
    PION_E2E_CCVER_SEED="$(_pion_ccver_path_m "$_pcv_fallback")"
    export PION_E2E_CCVER_SEED
    return 0
  fi
  [ -x "$_pcv_pionc" ] || return 0
  _pcv_dir="$_pcv_root/ccver_seed"
  _pcv_bin="$_pcv_dir/bin"
  case "$_bg_system" in
    MINGW*|MSYS*|CYGWIN*) _pcv_bin="$_pcv_dir/bin.exe" ;;
  esac
  mkdir -p "$_pcv_dir/pkg/src" "$_pcv_dir/cas"
  printf '[package]\nname = "ccseed"\nversion = "0.1.0"\n[link]\nc_sources = ["s.c"]\n' > "$_pcv_dir/pkg/pion.toml"
  printf 'int ccseed_val(void) { return 1; }\n' > "$_pcv_dir/pkg/s.c"
  printf 'extern "C" fn ccseed_val() -> Int = "ccseed_val"\npub fn main() -> Int { unsafe { ccseed_val() } }\n' > "$_pcv_dir/pkg/src/main.pion"
  _pcv_cas_m="$(_pion_ccver_path_m "$_pcv_dir/cas")"
  _pcv_bin_m="$(_pion_ccver_path_m "$_pcv_bin")"
  _pcv_pkg_m="$(_pion_ccver_path_m "$_pcv_dir/pkg")"
  _pcv_ok=0
  if [ -n "$_pcv_path" ]; then
    if ( export PATH="$_pcv_path"; PION_CACHE_DIR="$_pcv_cas_m" "$_pcv_pionc" build -o "$_pcv_bin_m" "$_pcv_pkg_m" >/dev/null 2>&1 ) && _pion_ccver_nonempty "$_pcv_dir/cas/ccver"; then
      _pcv_ok=1
    fi
  else
    if PION_CACHE_DIR="$_pcv_cas_m" "$_pcv_pionc" build -o "$_pcv_bin_m" "$_pcv_pkg_m" >/dev/null 2>&1 && _pion_ccver_nonempty "$_pcv_dir/cas/ccver"; then
      _pcv_ok=1
    fi
  fi
  if [ "$_pcv_ok" -eq 1 ]; then
    PION_E2E_CCVER_SEED="$_pcv_cas_m/ccver"
    export PION_E2E_CCVER_SEED
  fi
  rm -rf "$_pcv_dir/pkg" "$_pcv_bin"
}
