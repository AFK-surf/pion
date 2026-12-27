#!/bin/sh
# Run independent E2E commands concurrently, one `sh -c` per stdin line.
#
#   sh scripts/run-e2e-parallel.sh [-j N] <<'EOF'
#   sh "$ROOT_DIR/tests/e2e/p30a_bugs9_to_13/run_e2e.sh" "$PIONC"
#   PATH="$ORIG_PATH" sh "$ROOT_DIR/tests/e2e/p31a_ergonomics/run_e2e.sh" "$PIONC"
#   EOF
#
# Each line runs in its own `sh -c` (so `$VAR` expands there: export what the
# lines use) and its own process group, with stdout+stderr captured to a
# private file. A finished command prints `[PASS] <name> (<s>s)` plus the
# `[SUMMARY] ...` lines of its log (and its `::warning ...` GitHub annotations,
# unindented); a failed one
# prints `[FAIL] <name> (exit <rc>, <s>s)` followed by its full log. Every line
# runs even after a failure; the exit status is 1 if any failed. Blank lines and
# `#` comments are skipped. Put the slowest commands first (better packing).
#
# --shard i/N runs the lines whose trailing `# shard K` comment says K == i
# (a line without one: a stable hash of its name; scripts/e2e-shards.py).
# When N is not the shard count the list is marked for, every line goes by
# the hash of its name (deterministic, e.g. for a local --shard 0/2); under
# GitHub Actions that mismatch is an error instead.
#
# A line that starts with PION_E2E_IDLE=1 only waits (for a system timer, say) and
# takes next to no CPU: it runs from the start beside the N jobs, not as one of
# them, and is reported and counted like any other. Never mark one that computes.
#
# Jobs: -j N, else $PION_E2E_JOBS, else min(usable CPUs, 8).
# PION_E2E_VERBOSE=1 also prints the log of passing commands.
#
# Only put commands here that are independent of each other: each must work in
# its own mktemp -d / CAS, write nothing shared in the source tree or out/, and
# use ephemeral ports. Anything else stays serial in the calling script.
set -eu
# No `__pycache__` beside the scripts the E2E commands import: in a source tree
# without git, pkg_cli's "source tree changed" check would see the `.pyc`
# files a concurrent command just wrote.
export PYTHONDONTWRITEBYTECODE=1

JOBS="${PION_E2E_JOBS:-}"
SHARD="${PION_E2E_SHARD:-}"
while [ $# -gt 0 ]; do
  case "$1" in
    -j) JOBS="$2"; shift 2 ;;
    -j*) JOBS="${1#-j}"; shift ;;
    --shard) SHARD="$2"; shift 2 ;;
    --shard=*) SHARD="${1#--shard=}"; shift ;;
    *) echo "usage: run-e2e-parallel.sh [-j N] [--shard i/N] < commands" >&2; exit 2 ;;
  esac
done

# macOS /usr/bin/python3 is an xcrun shim that injects or rewrites SDKROOT,
# CPATH, and LIBRARY_PATH into child processes; SDKROOT and CPATH disable
# prebuilt std-c-obj (compiler/src/cli/std_prebuilt.pion). Restore the parent
# shell's exact values on Darwin (and drop helper vars on every platform).
_PION_SH_HAD_SDKROOT="${SDKROOT+1}"
_PION_SH_VAL_SDKROOT="${SDKROOT-}"
_PION_SH_HAD_CPATH="${CPATH+1}"
_PION_SH_VAL_CPATH="${CPATH-}"
_PION_SH_HAD_LIBRARY_PATH="${LIBRARY_PATH+1}"
_PION_SH_VAL_LIBRARY_PATH="${LIBRARY_PATH-}"
exec env \
  _PION_SH_HAD_SDKROOT="$_PION_SH_HAD_SDKROOT" \
  _PION_SH_VAL_SDKROOT="$_PION_SH_VAL_SDKROOT" \
  _PION_SH_HAD_CPATH="$_PION_SH_HAD_CPATH" \
  _PION_SH_VAL_CPATH="$_PION_SH_VAL_CPATH" \
  _PION_SH_HAD_LIBRARY_PATH="$_PION_SH_HAD_LIBRARY_PATH" \
  _PION_SH_VAL_LIBRARY_PATH="$_PION_SH_VAL_LIBRARY_PATH" \
  python3 -c '
import hashlib, os, re, shutil, signal, subprocess, sys, tempfile, threading, time
from concurrent.futures import ThreadPoolExecutor

for _k in ("SDKROOT", "CPATH", "LIBRARY_PATH"):
    _had = os.environ.pop("_PION_SH_HAD_" + _k, "")
    _val = os.environ.pop("_PION_SH_VAL_" + _k, "")
    if sys.platform == "darwin":
        if _had:
            os.environ[_k] = _val
        else:
            os.environ.pop(_k, None)

def usable_cpus():
    try:
        n = len(os.sched_getaffinity(0))
    except AttributeError:
        n = os.cpu_count() or 1
    # cgroup v2 CPU quota (containers / CI runners)
    try:
        q, p = open("/sys/fs/cgroup/cpu.max").read().split()[:2]
        if q != "max":
            n = min(n, max(1, int(q) // int(p)))
    except (OSError, ValueError):
        pass
    return max(1, n)

jobs_arg = sys.argv[1]
shard_arg = sys.argv[2]
jobs = int(jobs_arg) if jobs_arg else min(usable_cpus(), 8)
if jobs < 1:
    sys.exit("run-e2e-parallel: -j must be >= 1")
verbose = os.environ.get("PION_E2E_VERBOSE") == "1"

cmds = [l.strip() for l in sys.stdin.read().splitlines()]
cmds = [c for c in cmds if c and not c.startswith("#")]
def name_of(cmd):
    cmd = re.sub(r"\s+#\s*shard\s+[0-9]+\s*$", "", cmd)
    m = re.search(r"([A-Za-z0-9_.-]+/(?:e2e|tests)/[A-Za-z0-9_.-]+/run_[A-Za-z0-9_]+\.sh|[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/run_[A-Za-z0-9_]+\.sh|scripts/[A-Za-z0-9_.-]+\.sh)", cmd)
    base = m.group(1) if m else cmd[:80]
    gm = re.search(r"\.sh\"? --group ([A-Za-z0-9_]+)", cmd)
    if m and gm:
        base += " --group " + gm.group(1)
    sm = re.search(r"PION_SHARD=([0-9]+/[0-9]+)", cmd)
    return "%s [%s]" % (base, sm.group(1)) if sm else base

SHARD_MARK = re.compile(r"\s+#\s*shard\s+([0-9]+)\s*$")

def shard_of(cmd, n):
    # A command line ends in `# shard K` (its CI shard: scripts/e2e-shards.py
    # check / rebalance keep these balanced by predicted wall time); a line a
    # script generates (e.g. one per std package) without it goes to a stable
    # hash of its name, so adding a suite never moves the others.
    m = SHARD_MARK.search(cmd)
    if m:
        return int(m.group(1))
    return int(hashlib.sha256(name_of(cmd).encode()).hexdigest(), 16) % n

if shard_arg:
    m = re.fullmatch(r"(\d+)/(\d+)", shard_arg)
    if not m:
        sys.exit("run-e2e-parallel: --shard must be i/N (0 <= i < N)")
    si, sn = int(m.group(1)), int(m.group(2))
    if sn < 1 or si < 0 or si >= sn:
        sys.exit("run-e2e-parallel: invalid --shard %s" % shard_arg)
    marks = [int(m.group(1)) for c in cmds for m in [SHARD_MARK.search(c)] if m]
    if marks and max(marks) + 1 != sn:
        if os.environ.get("GITHUB_ACTIONS") == "true":
            # In CI this is a stale list or matrix, never a choice: fail, do not reshuffle.
            sys.exit("run-e2e-parallel: --shard %s but the list is marked for %d shards (python3 scripts/e2e-shards.py check / rebalance)" % (shard_arg, max(marks) + 1))
        # Not the CI shard count of this list (e.g. a local --shard 0/2 of the
        # 3-shard macOS list): every line goes by the hash of its name.
        print("run-e2e-parallel: --shard %s: the list is marked for %d shards; all lines by name hash" % (shard_arg, max(marks) + 1), flush=True)
        cmds = [c for c in cmds if int(hashlib.sha256(name_of(c).encode()).hexdigest(), 16) % sn == si]
    else:
        cmds = [c for c in cmds if shard_of(c, sn) == si]

def make_shm_tmpdir():
    # On Linux, when the caller did not pin a custom TMPDIR, place this batch'\''s
    # temporary files on /dev/shm (tmpfs) if it has >= 1 GiB free and allows
    # executing binaries/scripts (many E2E suites compile and run executables
    # inside mktemp -d). Fall back seamlessly on macOS, Windows, small /dev/shm,
    # or noexec mounts.
    if not sys.platform.startswith("linux"):
        return None
    raw_tmp = os.environ.get("TMPDIR", "")
    if raw_tmp and os.path.normpath(raw_tmp) != "/tmp":
        return None
    shm = "/dev/shm"
    try:
        if not (os.path.isdir(shm) and os.access(shm, os.W_OK | os.X_OK)):
            return None
        st = os.statvfs(shm)
        if st.f_bavail * st.f_frsize < 1024 * 1024 * 1024:
            return None
        d = tempfile.mkdtemp(prefix="pion-e2e-tmp-", dir=shm)
    except OSError:
        return None
    probe = os.path.join(d, ".exec-probe.sh")
    try:
        with open(probe, "w") as f:
            f.write("#!/bin/sh\nexit 0\n")
        os.chmod(probe, 0o700)
        rc = subprocess.run([probe], stdin=subprocess.DEVNULL,
                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode
        os.unlink(probe)
        if rc != 0:
            shutil.rmtree(d, ignore_errors=True)
            return None
    except OSError:
        shutil.rmtree(d, ignore_errors=True)
        return None
    return d

procs = set()
proc_lock = threading.Lock()  # guards procs + the stopping check before each Popen
stopping = threading.Event()  # set by SIGINT/SIGTERM: start nothing new
out_lock = threading.Lock()
shm_tmp = make_shm_tmpdir()
if shm_tmp:
    os.environ["TMPDIR"] = shm_tmp
    log_dir = tempfile.mkdtemp(prefix="pion-e2e-par-", dir=shm_tmp)
else:
    log_dir = tempfile.mkdtemp(prefix="pion-e2e-par-")

def run(idx_cmd):
    idx, cmd = idx_cmd
    log_path = os.path.join(log_dir, "%03d.log" % idx)
    t0 = time.time()
    with open(log_path, "wb") as log:
        with proc_lock:
            if stopping.is_set():
                return (cmd, 130, 0.0, 0.0)
            child_env = dict(os.environ)
            child_env["PION_BG_INHERIT_PG"] = "1"
            p = subprocess.Popen(["sh", "-c", cmd], stdin=subprocess.DEVNULL,
                                 stdout=log, stderr=subprocess.STDOUT,
                                 env=child_env,
                                 start_new_session=True)
            procs.add(p)
        cpu = 0.0
        if hasattr(os, "wait4"):
            # wait4 also gives the CPU time (user + sys) of the command and every
            # descendant it waited for: the work a shard has to fit on its cores.
            _, status, ru = os.wait4(p.pid, 0)
            rc = os.waitstatus_to_exitcode(status)
            p.returncode = rc
            cpu = ru.ru_utime + ru.ru_stime
        else:
            rc = p.wait()
        # Reap any straggling descendants (incl. reparented grandchildren) still
        # left in the isolated session after the leader exits.
        if pg_alive(p.pid):
            with out_lock:
                print("[WARN] %s: reaping straggler process(es) in pgid %d" % (name_of(cmd), p.pid), file=sys.stderr, flush=True)
            try:
                os.killpg(p.pid, signal.SIGTERM)
            except OSError:
                pass
            reap_deadline = time.time() + 0.3
            while time.time() < reap_deadline and pg_alive(p.pid):
                time.sleep(0.02)
            if pg_alive(p.pid):
                try:
                    os.killpg(p.pid, signal.SIGKILL)
                except OSError:
                    pass
                kill_deadline = time.time() + 0.5
                while time.time() < kill_deadline and pg_alive(p.pid):
                    time.sleep(0.02)
        with proc_lock:
            procs.discard(p)
    if stopping.is_set():
        return (cmd, rc, time.time() - t0, cpu)  # interrupted: kill_all reports and exits
    dt = time.time() - t0
    with open(log_path, "rb") as f:
        text = f.read().decode("utf-8", "replace")
    os.unlink(log_path)
    with out_lock:
        if rc == 0:
            print("[PASS] %s (%.1fs, cpu %.1fs)" % (name_of(cmd), dt, cpu), flush=True)
            if verbose:
                sys.stdout.write(text)
            else:
                for line in text.splitlines():
                    if line.startswith("[SUMMARY] "):
                        print("  " + line, flush=True)
                    elif line.startswith("::warning "):
                        # A GitHub Actions annotation (a suite that ended
                        # SKIPPED says why), kept at the start of the line.
                        print(line, flush=True)
        else:
            print("[FAIL] %s (exit %d, %.1fs, cpu %.1fs)\n--- command: %s\n--- log:" % (name_of(cmd), rc, dt, cpu, cmd), flush=True)
            sys.stdout.write(text)
            print("--- end of %s" % name_of(cmd), flush=True)
    return (cmd, rc, dt, cpu)

def pg_alive(pid):
    # Probe the process group, not p.poll(): the worker thread blocked in
    # p.wait() holds the Popen _waitpid_lock, so poll() here would report
    # "running" until the whole grace period has passed.
    try:
        os.killpg(pid, 0)
        return True
    except (ProcessLookupError, PermissionError):
        return False

def kill_all(signum, _frame):
    # Never start queued commands, give running ones SIGTERM (their own
    # `trap ... EXIT` cleanups run), SIGKILL what is left after ~0.5 s, and
    # exit at once without waiting for the pool.
    stopping.set()
    with proc_lock:
        running = list(procs)
    for p in running:
        try:
            os.killpg(p.pid, signal.SIGTERM)
        except OSError:
            pass
    deadline = time.time() + 0.5
    while time.time() < deadline and any(pg_alive(p.pid) for p in running):
        time.sleep(0.02)
    for p in running:
        try:
            os.killpg(p.pid, signal.SIGKILL)
        except OSError:
            pass
    shutil.rmtree(log_dir, ignore_errors=True)
    if shm_tmp:
        shutil.rmtree(shm_tmp, ignore_errors=True)
    sys.stdout.flush()
    os._exit(128 + signum)

signal.signal(signal.SIGINT, kill_all)
signal.signal(signal.SIGTERM, kill_all)

t0 = time.time()
print("run-e2e-parallel: %d command(s), -j %d%s" % (len(cmds), jobs, " (TMPDIR=/dev/shm)" if shm_tmp else ""), flush=True)
try:
    idle = [x for x in enumerate(cmds) if x[1].startswith("PION_E2E_IDLE=1 ")]
    busy = [x for x in enumerate(cmds) if x not in idle]
    with ThreadPoolExecutor(max_workers=max(1, len(idle))) as beside, ThreadPoolExecutor(max_workers=jobs) as pool:
        waiting = beside.map(run, idle)
        results = list(pool.map(run, busy)) + list(waiting)
finally:
    shutil.rmtree(log_dir, ignore_errors=True)
    if shm_tmp:
        shutil.rmtree(shm_tmp, ignore_errors=True)
failed = [r for r in results if r[1] != 0]
print("run-e2e-parallel: %d passed, %d failed, wall %.1fs (serial sum %.1fs, cpu sum %.1fs)" % (
    len(results) - len(failed), len(failed), time.time() - t0, sum(r[2] for r in results),
    sum(r[3] for r in results)), flush=True)
for cmd, rc, _, _ in failed:
    print("FAIL: %s (exit %d)" % (name_of(cmd), rc), file=sys.stderr)
sys.exit(1 if failed else 0)
' "$JOBS" "$SHARD"
