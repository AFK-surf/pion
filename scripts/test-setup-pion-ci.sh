#!/bin/sh
# Unit tests for .github/actions/setup-pion/setup-pion-ci.py and the per-commit toolchain
# publisher scripts/ci-toolchain.py (POSIX sh + Python 3 stdlib; local HTTP only, no network).
# Runs on Linux, macOS and Windows (Git Bash / MSYS2 with a native Windows Python).
#
# Usage: sh scripts/test-setup-pion-ci.sh
#        PION_TEST_REAL_PIONC=<pionc> sh scripts/test-setup-pion-ci.sh   # + contract check against a real pionc
#        PION_SETUP_TEST_ONLY=toolchain sh scripts/test-setup-pion-ci.sh   # only the per-commit toolchain section
#        PION_SETUP_TEST_SKIP=toolchain sh scripts/test-setup-pion-ci.sh   # all but that section
#        PION_SETUP_TEST_ONLY=toolchain-windows sh scripts/test-setup-pion-ci.sh   # its Windows-only cases (test-windows.sh)
#        PION_SETUP_TEST_ONLY=host sh scripts/test-setup-pion-ci.sh   # only what depends on the host (verify-all.sh on macOS)
#        PION_SETUP_TEST_DEADLINE_S=<s>: exit 1 with what failed or never finished past <s> seconds
# In GitHub Actions the toolchain section (PION_SETUP_TEST_ONLY=toolchain / toolchain-windows)
# runs only when a file in TOOLCHAIN_INPUTS changed since the base (pull request: its base
# commit; main push: the previous commit; anything it cannot tell: it runs). The check that
# TOOLCHAIN_INPUTS covers every repository file the toolchain code refers to always runs.
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
exec python3 - "$ROOT/.github/actions/setup-pion/setup-pion-ci.py" "$ROOT/scripts/ci-toolchain.py" <<'PYEOF'
import atexit
import ctypes
import hashlib
import http.server
import io
import json
import os
import queue
import re
import shutil
import signal
import socket
import stat
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
import urllib.parse
import zipfile

SCRIPT = os.path.abspath(sys.argv[1])
PUBLISHER = os.path.abspath(sys.argv[2])
STORE_STALL_S = 4  # a stalled object store: longer than the 1 s per-read wait the tests inject
PY = sys.executable
WIN = os.name == "nt"
FAILS = []
PASSED = 0
DAY = "2026-12-10"

# Pre-warmed single-threaded POSIX fork-server: imports the heavy stdlib modules once so each
# isolated Python test invocation runs in its own real OS child process (own PID, env, cwd,
# stdout/stderr, audit hook, Watchdog os._exit) in ~3 ms instead of ~300 ms of repeated imports.
# On Windows (no os.fork), py_run falls back directly to subprocess.run.
_FORK_SERVER_SRC = r"""
import argparse, concurrent.futures, datetime, fnmatch, glob, hashlib, http.client
import importlib.util, json, math, os, platform, re, runpy, select, shlex, shutil
import signal, socket, stat, struct, subprocess, sys, tarfile, tempfile, threading
import time, traceback, urllib.error, urllib.parse, urllib.request, zipfile

sock_path = sys.argv[1]
srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
srv.bind(sock_path)
srv.listen(128)
srv.setblocking(False)
# Publish readiness only after listen() so clients never race bind() vs listen().
with open(sock_path + ".ready", "wb"):
    pass
active = {}  # pid -> conn

def reap():
    while True:
        try:
            pid, status = os.waitpid(-1, os.WNOHANG)
        except ChildProcessError:
            break
        if pid <= 0:
            break
        conn = active.pop(pid, None)
        if conn is not None:
            rc = os.waitstatus_to_exitcode(status)
            try:
                conn.sendall(f"EXIT {rc}\n".encode())
            except OSError:
                pass
            try:
                conn.close()
            except OSError:
                pass

def handle_req(conn):
    buf = b""
    conn.settimeout(5.0)
    while b"\n" not in buf:
        chunk = conn.recv(65536)
        if not chunk:
            conn.close()
            return
        buf += chunk
    req = json.loads(buf.split(b"\n", 1)[0].decode("utf-8"))
    pid = os.fork()
    if pid == 0:
        try:
            srv.close()
            conn.close()
            for c in active.values():
                try:
                    c.close()
                except OSError:
                    pass
            devnull = os.open(os.devnull, os.O_RDONLY)
            os.dup2(devnull, 0)
            os.close(devnull)
            out_fd = os.open(req["out"], os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            err_fd = os.open(req["err"], os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            os.dup2(out_fd, 1)
            os.dup2(err_fd, 2)
            os.close(out_fd)
            os.close(err_fd)
            os.environ.clear()
            os.environ.update(req["env"])
            sys.dont_write_bytecode = bool(os.environ.get("PYTHONDONTWRITEBYTECODE"))
            if req.get("cwd"):
                os.chdir(req["cwd"])
            script = req["script"]
            sys.argv = [script] + req["args"]
            if req.get("isolated"):
                sys.path = [p for p in sys.path if p and p != os.getcwd()]
            else:
                sys.path.insert(0, os.path.dirname(os.path.abspath(script)))
            audit_log = req.get("audit_log")
            if audit_log:
                def _hook(event, args, _log=audit_log):
                    if event == "subprocess.Popen":
                        with open(_log, "a") as f:
                            f.write(str(list(args[1])[0] if not isinstance(args[1], (str, bytes)) else args[1]) + "\n")
                    elif event in ("os.posix_spawn", "os.exec", "os.system", "os.spawn", "os.fork", "os.forkpty", "os.startfile", "os.popen"):
                        with open(_log, "a") as f:
                            f.write(event + "\n")
                sys.addaudithook(_hook)
            rc = 0
            try:
                runpy.run_path(script, run_name="__main__")
            except SystemExit as e:
                if e.code is None:
                    rc = 0
                elif isinstance(e.code, int):
                    rc = e.code
                else:
                    sys.stderr.write(str(e.code) + "\n")
                    rc = 1
            except BaseException:
                traceback.print_exc()
                rc = 1
            finally:
                try:
                    sys.stdout.flush()
                    sys.stderr.flush()
                except Exception:
                    pass
            os._exit(rc & 0xFF)
        except BaseException:
            os._exit(1)
    active[pid] = conn
    try:
        conn.sendall(f"PID {pid}\n".encode())
    except OSError:
        conn.close()
        active.pop(pid, None)

def stop_all(_s, _f):
    for p in list(active):
        try:
            os.kill(p, signal.SIGTERM)
        except OSError:
            pass
    os._exit(0)

signal.signal(signal.SIGTERM, stop_all)
signal.signal(signal.SIGINT, stop_all)

while True:
    reap()
    try:
        r, _, _ = select.select([srv], [], [], 0.02 if active else 0.5)
    except InterruptedError:
        continue
    if srv in r:
        while True:
            try:
                conn, _ = srv.accept()
            except BlockingIOError:
                break
            handle_req(conn)
"""

_FORK_LOCK = threading.Lock()
_FORK_DIR = None
_FORK_SOCK = None
_FORK_PROC = None


def _ensure_fork_server():
    global _FORK_DIR, _FORK_SOCK, _FORK_PROC
    if WIN or os.environ.get("PION_SETUP_TEST_NO_FORK") == "1" or not hasattr(os, "fork") or not hasattr(socket, "AF_UNIX"):
        return None
    if _FORK_SOCK is not None and _FORK_PROC is not None and _FORK_PROC.poll() is None:
        return _FORK_SOCK
    with _FORK_LOCK:
        if _FORK_SOCK is not None and _FORK_PROC is not None and _FORK_PROC.poll() is None:
            return _FORK_SOCK
        _FORK_DIR = tempfile.mkdtemp(prefix="sp-")
        sock_path = os.path.join(_FORK_DIR, "s")
        if len(sock_path.encode("utf-8")) > 95:
            shutil.rmtree(_FORK_DIR, ignore_errors=True)
            _FORK_DIR = None
            return None
        _FORK_PROC = subprocess.Popen([PY, "-c", _FORK_SERVER_SRC, sock_path], stdin=subprocess.DEVNULL,
                                      stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        deadline = time.monotonic() + 10.0
        while time.monotonic() < deadline:
            if _FORK_PROC.poll() is not None:
                return None
            if os.path.exists(sock_path + ".ready"):
                _FORK_SOCK = sock_path
                return _FORK_SOCK
            time.sleep(0.01)
        return None


def _stop_fork_server():
    global _FORK_DIR, _FORK_SOCK, _FORK_PROC
    proc = _FORK_PROC
    d = _FORK_DIR
    _FORK_PROC = None
    _FORK_SOCK = None
    _FORK_DIR = None
    if proc is not None and proc.poll() is None:
        try:
            proc.terminate()
            proc.wait(timeout=2)
        except Exception:
            try:
                proc.kill()
            except Exception:
                pass
    if d:
        shutil.rmtree(d, ignore_errors=True)
    _stop_win_workers()


# Persistent Windows Python worker pool: avoids ~100 fresh python.exe startups and stdlib
# imports on Windows where os.fork/AF_UNIX do not exist. Each request executes the compiled
# script with fresh __main__ globals, isolated env/cwd/argv, and fd-level stdout/stderr capture.
_WIN_WORKER_SRC = r"""
import argparse, concurrent.futures, datetime, fnmatch, glob, hashlib, http.client
import importlib.util, json, math, os, platform, re, runpy, select, shlex, shutil
import signal, socket, stat, struct, subprocess, sys, tarfile, tempfile, threading
import time, traceback, urllib.error, urllib.parse, urllib.request, zipfile

proto_out = os.fdopen(os.dup(1), "wb", buffering=0)
proto_in = os.fdopen(os.dup(0), "rb")
base_path = [p for p in sys.path if p != ""]
code_cache = {}
devnull_fd = os.open(os.devnull, os.O_RDONLY)
_real_os_exit = os._exit
_exit_lock = threading.Lock()
_exit_sent = [False]

def _send_exit(code, dirty):
    with _exit_lock:
        if _exit_sent[0]:
            return
        _exit_sent[0] = True
    try:
        sys.stdout.flush()
        sys.stderr.flush()
    except Exception:
        pass
    tag = b"EXIT_DIRTY" if dirty else b"EXIT"
    try:
        proto_out.write(b"%s %d\n" % (tag, code))
    except OSError:
        pass

def _worker_os_exit(code=0):
    code = int(code)
    _send_exit(code, True)
    _real_os_exit(code)

os._exit = _worker_os_exit

def run_one(req):
    with _exit_lock:
        _exit_sent[0] = False
    tempfile.tempdir = None
    out_fd = os.open(req["out"], os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    err_fd = os.open(req["err"], os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    old_in = os.dup(0)
    old_out = os.dup(1)
    old_err = os.dup(2)
    old_cwd = os.getcwd()
    old_env = dict(os.environ)
    rc = 0
    try:
        os.dup2(devnull_fd, 0)
        os.dup2(out_fd, 1)
        os.dup2(err_fd, 2)
        os.close(out_fd); out_fd = -1
        os.close(err_fd); err_fd = -1
        os.environ.clear()
        os.environ.update(req["env"])
        sys.dont_write_bytecode = bool(os.environ.get("PYTHONDONTWRITEBYTECODE"))
        if req.get("cwd"):
            os.chdir(req["cwd"])
        script = req["script"]
        sys.argv = [script] + req["args"]
        sdir = os.path.dirname(os.path.abspath(script))
        sys.path = [sdir] + [p for p in base_path if p != sdir]
        st = os.stat(script)
        key = (script, st.st_mtime_ns, st.st_size)
        code = code_cache.get(key)
        if code is None:
            with open(script, "rb") as sf:
                code = compile(sf.read(), script, "exec")
            code_cache[key] = code
        ns = {"__name__": "__main__", "__file__": script, "__package__": None, "__cached__": None}
        try:
            exec(code, ns)
        except SystemExit as e:
            if e.code is None:
                rc = 0
            elif isinstance(e.code, int):
                rc = e.code
            else:
                sys.stderr.write(str(e.code) + "\n")
                rc = 1
        except BaseException:
            traceback.print_exc()
            rc = 1
        finally:
            try:
                sys.stdout.flush()
                sys.stderr.flush()
            except Exception:
                pass
    finally:
        if out_fd >= 0:
            os.close(out_fd)
        if err_fd >= 0:
            os.close(err_fd)
        os.dup2(old_in, 0); os.close(old_in)
        os.dup2(old_out, 1); os.close(old_out)
        os.dup2(old_err, 2); os.close(old_err)
        try:
            os.chdir(old_cwd)
        except OSError:
            pass
        os.environ.clear()
        os.environ.update(old_env)
        sys.path = list(base_path)
    return rc, threading.active_count() > 1

while True:
    line = proto_in.readline()
    if not line:
        break
    req = json.loads(line.decode("utf-8"))
    rc, dirty = run_one(req)
    _send_exit(rc, dirty)
"""

_WIN_WORKERS_LOCK = threading.Lock()
_WIN_WORKERS_ALL = []
_WIN_WORKERS_ERRS = {}
_WIN_WORKERS_SPAWNING = 0
_WIN_WORKERS_FREE = queue.Queue()
_WIN_WORKER_DIR = None
_WIN_WORKER_MAX = 4


def _ensure_win_worker_dir():
    global _WIN_WORKER_DIR
    with _WIN_WORKERS_LOCK:
        if _WIN_WORKER_DIR is None:
            _WIN_WORKER_DIR = tempfile.mkdtemp(prefix="spw-")
        return _WIN_WORKER_DIR


def _read_win_worker_err(proc):
    with _WIN_WORKERS_LOCK:
        path = _WIN_WORKERS_ERRS.get(proc.pid)
    if not path:
        return ""
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            data = f.read()
        return data[-2000:].strip()
    except OSError:
        return ""


def _drop_win_worker(proc):
    with _WIN_WORKERS_LOCK:
        try:
            _WIN_WORKERS_ALL.remove(proc)
        except ValueError:
            pass
        err_path = _WIN_WORKERS_ERRS.pop(proc.pid, None)
    if proc.poll() is None:
        try:
            proc.kill()
        except OSError:
            pass
    try:
        proc.wait(timeout=2)
    except Exception:
        pass
    if err_path:
        try:
            os.unlink(err_path)
        except OSError:
            pass


def _spawn_win_worker(wdir):
    global _WIN_WORKERS_SPAWNING
    err_fd, err_path = tempfile.mkstemp(dir=wdir, prefix="werr-")
    os.close(err_fd)
    err_f = None
    try:
        err_f = open(err_path, "wb")
        proc = subprocess.Popen(
            [PY, "-c", _WIN_WORKER_SRC],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=err_f,
        )
        err_f.close()
        err_f = None
        with _WIN_WORKERS_LOCK:
            _WIN_WORKERS_ALL.append(proc)
            _WIN_WORKERS_ERRS[proc.pid] = err_path
        return proc
    except BaseException:
        if err_f is not None:
            err_f.close()
        try:
            os.unlink(err_path)
        except OSError:
            pass
        raise
    finally:
        with _WIN_WORKERS_LOCK:
            _WIN_WORKERS_SPAWNING -= 1


def _acquire_win_worker(wdir, argv, timeout):
    global _WIN_WORKERS_SPAWNING
    deadline = time.monotonic() + timeout
    while True:
        try:
            proc = _WIN_WORKERS_FREE.get_nowait()
            if proc.poll() is None:
                return proc
            _drop_win_worker(proc)
            continue
        except queue.Empty:
            pass
        should_spawn = False
        dead = []
        with _WIN_WORKERS_LOCK:
            alive = []
            for p in _WIN_WORKERS_ALL:
                if p.poll() is None:
                    alive.append(p)
                else:
                    dead.append(p)
            _WIN_WORKERS_ALL[:] = alive
            if len(alive) + _WIN_WORKERS_SPAWNING < _WIN_WORKER_MAX:
                _WIN_WORKERS_SPAWNING += 1
                should_spawn = True
        for p in dead:
            _drop_win_worker(p)
        if should_spawn:
            return _spawn_win_worker(wdir)
        rem = deadline - time.monotonic()
        if rem <= 0:
            raise subprocess.TimeoutExpired(argv, timeout)
        try:
            proc = _WIN_WORKERS_FREE.get(timeout=min(0.5, rem))
            if proc.poll() is None:
                return proc
            _drop_win_worker(proc)
        except queue.Empty:
            pass


def _stop_win_workers():
    global _WIN_WORKER_DIR, _WIN_WORKERS_SPAWNING
    with _WIN_WORKERS_LOCK:
        procs = list(_WIN_WORKERS_ALL)
        _WIN_WORKERS_ALL.clear()
        errs = list(_WIN_WORKERS_ERRS.values())
        _WIN_WORKERS_ERRS.clear()
        _WIN_WORKERS_SPAWNING = 0
        d = _WIN_WORKER_DIR
        _WIN_WORKER_DIR = None
    while not _WIN_WORKERS_FREE.empty():
        try:
            _WIN_WORKERS_FREE.get_nowait()
        except queue.Empty:
            break
    for proc in procs:
        if proc.poll() is None:
            try:
                proc.stdin.close()
            except OSError:
                pass
            try:
                proc.wait(timeout=1)
            except Exception:
                try:
                    proc.kill()
                except Exception:
                    pass
    for p in errs:
        try:
            os.unlink(p)
        except OSError:
            pass
    if d:
        shutil.rmtree(d, ignore_errors=True)


def _win_pool_run(argv, script, args, env, cwd, timeout):
    wdir = _ensure_win_worker_dir()
    out_fd, out_path = tempfile.mkstemp(dir=wdir, prefix="out-")
    err_fd, err_path = tempfile.mkstemp(dir=wdir, prefix="err-")
    os.close(out_fd)
    os.close(err_fd)
    proc = _acquire_win_worker(wdir, argv, timeout)
    reusable = False
    try:
        payload = json.dumps({
            "script": script,
            "args": args,
            "env": dict(os.environ if env is None else env),
            "cwd": cwd or os.getcwd(),
            "out": out_path,
            "err": err_path,
        }).encode("utf-8") + b"\n"
        proc.stdin.write(payload)
        proc.stdin.flush()
        holder = [None]
        def _read():
            holder[0] = proc.stdout.readline()
        t = threading.Thread(target=_read, daemon=True)
        t.start()
        t.join(timeout)
        if t.is_alive():
            _drop_win_worker(proc)
            raise subprocess.TimeoutExpired(argv, timeout)
        reply = holder[0]
        if not reply or not (reply.startswith(b"EXIT ") or reply.startswith(b"EXIT_DIRTY ")):
            werr = _read_win_worker_err(proc)
            extra = f"\nworker stderr:\n{werr}" if werr else ""
            raise RuntimeError(f"win worker closed unexpectedly: {reply!r}{extra}")
        parts = reply.split(None, 1)
        reusable = (parts[0] == b"EXIT")
        rc = int(parts[1].strip())
        with open(out_path, encoding="utf-8", errors="replace") as f:
            stdout = f.read()
        with open(err_path, encoding="utf-8", errors="replace") as f:
            stderr = f.read()
        return subprocess.CompletedProcess(argv, rc, stdout, stderr)
    finally:
        if reusable and proc.poll() is None:
            _WIN_WORKERS_FREE.put(proc)
        else:
            _drop_win_worker(proc)
        for p in (out_path, err_path):
            try:
                os.unlink(p)
            except OSError:
                pass


atexit.register(_stop_fork_server)


def py_run(argv, env=None, cwd=None, timeout=90):
    """Run a Python script command via the pre-warmed POSIX fork-server (or persistent Windows
    worker pool) when applicable, else subprocess.run."""
    if WIN and os.environ.get("PION_SETUP_TEST_NO_FORK") != "1" and argv and argv[0] == PY:
        if len(argv) >= 2 and not argv[1].startswith("-"):
            return _win_pool_run(argv, argv[1], list(argv[2:]), env, cwd, timeout)
    sock_path = _ensure_fork_server() if argv and argv[0] == PY else None
    script = None
    args = None
    audit_log = None
    isolated = False
    if sock_path:
        if len(argv) >= 2 and not argv[1].startswith("-"):
            script, args = argv[1], list(argv[2:])
        elif len(argv) >= 3 and argv[1] == "-I" and not argv[2].startswith("-"):
            script, args, isolated = argv[2], list(argv[3:]), True
        elif len(argv) >= 5 and argv[1] == "-c" and argv[2] == AUDIT_BOOT:
            audit_log, script, args = argv[3], argv[4], list(argv[5:])
    if not sock_path or not script:
        return subprocess.run(argv, env=env, cwd=cwd, capture_output=True, text=True, timeout=timeout)
    out_fd, out_path = tempfile.mkstemp(dir=_FORK_DIR, prefix="out-")
    err_fd, err_path = tempfile.mkstemp(dir=_FORK_DIR, prefix="err-")
    os.close(out_fd)
    os.close(err_fd)
    child_pid = None
    conn = None
    try:
        conn = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        conn.settimeout(timeout)
        conn.connect(sock_path)
        payload = json.dumps({
            "script": script,
            "args": args,
            "env": dict(os.environ if env is None else env),
            "cwd": cwd or os.getcwd(),
            "out": out_path,
            "err": err_path,
            "audit_log": audit_log,
            "isolated": isolated,
        }).encode("utf-8") + b"\n"
        conn.sendall(payload)
        buf = b""
        rc = None
        while rc is None:
            chunk = conn.recv(4096)
            if not chunk:
                break
            buf += chunk
            while b"\n" in buf:
                line, buf = buf.split(b"\n", 1)
                s = line.decode("utf-8", "replace")
                if s.startswith("PID "):
                    child_pid = int(s[4:])
                elif s.startswith("EXIT "):
                    rc = int(s[5:])
        if rc is None:
            raise RuntimeError("fork-server closed connection before child exit")
        with open(out_path, encoding="utf-8", errors="replace") as f:
            stdout = f.read()
        with open(err_path, encoding="utf-8", errors="replace") as f:
            stderr = f.read()
        return subprocess.CompletedProcess(argv, rc, stdout, stderr)
    except socket.timeout:
        if child_pid is not None and child_pid > 0:
            try:
                os.kill(child_pid, signal.SIGKILL)
            except OSError:
                pass
        raise subprocess.TimeoutExpired(argv, timeout)
    finally:
        if conn is not None:
            try:
                conn.close()
            except OSError:
                pass
        for p in (out_path, err_path):
            try:
                os.unlink(p)
            except OSError:
                pass


CHECK_LOCK = threading.Lock()


def _thread_crash(args):
    """Any exception escaping any thread (a bare threading.Thread included) fails the run."""
    import traceback

    check(f"thread.{args.thread.name if args.thread else '?'}.crashed", False,
          "".join(traceback.format_exception(args.exc_type, args.exc_value, args.exc_traceback))[-1500:])


threading.excepthook = _thread_crash


def parallel(*fns, timeout=600, width=None):
    """Run `fns` side by side and wait for all; returns their results in order. An exception in
    one (an assertion or a TimeoutExpired included) is recorded as a failure, never lost, and a
    worker still running after `timeout` seconds is a failure too (a hang detector only, far past
    any slow machine; PION_SETUP_TEST_DEADLINE_S is the budget)."""
    import traceback

    results = [None] * len(fns)
    gate = threading.Semaphore(width or len(fns) or 1)

    def run(i, fn):
        with gate:
            t0 = time.time()
            try:
                results[i] = fn()
            except BaseException:
                check(f"{getattr(fn, '__name__', 'worker')}.crashed", False, traceback.format_exc()[-1500:])
            finally:
                with CHECK_LOCK:
                    CASE_TIMES.append((time.time() - t0, getattr(fn, "__name__", "worker")))

    ts = [threading.Thread(target=run, args=(i, fn), name=getattr(fn, "__name__", "worker"), daemon=True) for i, fn in enumerate(fns)]
    for t in ts:
        t.start()
    end = time.time() + timeout
    for t in ts:
        t.join(max(0.0, end - time.time()))
        if t.is_alive():
            check(f"{t.name}.hung", False, f"still running after {timeout}s")
    return results


# (seconds, name) of every worker parallel() ran: the toolchain section prints the slowest
# ([CASE_TIME]), so the cost of each case on a CI runner is in its log.
CASE_TIMES = []


def check(name, cond, detail=""):
    global PASSED
    with CHECK_LOCK:  # the toolchain section runs groups in threads
        if cond:
            PASSED += 1
        else:
            FAILS.append(f"{name}: {detail}")


def read_kv(path):
    out = {}
    if os.path.exists(path):
        with open(path, encoding="utf-8") as f:
            for line in f:
                line = line.rstrip("\n")
                if "=" in line:
                    k, v = line.split("=", 1)
                    out[k] = v
    return out


def write(path, data=b"x", mtime=None):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as f:
        f.write(data)
    if mtime is not None:
        os.utime(path, (mtime, mtime))


REAL_PIONC = os.environ.get("PION_TEST_REAL_PIONC", "")
# Toolchain variables a real pionc needs (qbe, runtime); mocks must not see them.
TOOLCHAIN_ENV = ("PION_QBE", "PION_RT_LIB", "PION_RT_CLI_LIB", "PION_SIMD_RT_LIB", "PION_WASM_RT", "PION_STD_DIR")


class Run:
    def __init__(self, tmp, sub, env_extra, inputs=None, argv=(), keep_toolchain_env=False):
        env_extra = dict(env_extra)
        self.dir = tempfile.mkdtemp(dir=tmp, prefix=f"{sub}-")
        self.genv = os.path.join(self.dir, "github_env")
        self.gout = os.path.join(self.dir, "github_output")
        self.gpath = os.path.join(self.dir, "github_path")
        cwd = env_extra.pop("_CWD", tmp)
        e = dict(os.environ)
        for k in list(e):
            if keep_toolchain_env and k in TOOLCHAIN_ENV:
                continue
            if k.startswith(("PION_", "GITHUB_", "RUNNER_", "JOB_START")) or k in ("CC", "ImageVersion"):
                del e[k]
        e.update({
            "RUNNER_TEMP": os.path.join(self.dir, "runner_temp"),
            "RUNNER_OS": "Linux",
            "RUNNER_ARCH": "X64",
            "GITHUB_ENV": self.genv,
            "GITHUB_OUTPUT": self.gout,
            "GITHUB_PATH": self.gpath,
            "GITHUB_JOB": "linux",
            "GITHUB_REF": "refs/heads/main",
            "PION_SETUP_UTC_DAY": DAY,
        })
        os.makedirs(e["RUNNER_TEMP"], exist_ok=True)
        for k, v in (inputs or {}).items():
            e["PION_SETUP_IN_" + k.upper().replace("-", "_")] = v
        e.update(env_extra)
        self.env = e
        self.proc = py_run([PY, SCRIPT, sub, *argv], env=e, cwd=cwd)
        self.out = read_kv(self.gout)
        self.genv_kv = read_kv(self.genv)
        self.log = self.proc.stdout + self.proc.stderr


def restore(tmp, ws, inputs, keep_toolchain_env=False, **env_extra):
    env_extra.setdefault("_CWD", ws)
    base = {"locks": "**/pion.lock"}
    base.update(inputs)
    return Run(tmp, "restore", env_extra, base, keep_toolchain_env=keep_toolchain_env)


def save_env(r, **extra):
    """Environment a later `mode: save` step sees after `restore` + `record-hits`."""
    e = dict(r.genv_kv)
    e.setdefault("PION_SETUP_CAS_HIT", "false")
    e.setdefault("PION_SETUP_GIT_HIT", "false")
    e["JOB_START_EPOCH"] = "1000"
    e["PION_SETUP_NOW"] = "1060"
    e.update(extra)
    return e


MOCK_SRC = r'''
import json, os, sys
cfg = json.load(open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "mock.json")))
args = sys.argv[1:]
if cfg.get("log"):
    with open(cfg["log"], "a") as f:
        f.write(json.dumps({"argv": args, "PION_RT_LIB": os.environ.get("PION_RT_LIB", "")}) + "\n")
if args[:2] == ["cache", "key"] and cfg.get("key") is not None:
    print("note: noise line before the JSON")
    print(cfg["key"])
    sys.exit(cfg.get("key_rc", 0))
if args[:2] == ["cache", "pack-ci"] and cfg.get("key") is not None:
    print(json.dumps({"ok": cfg.get("pack_ok", True), "action": "pack-ci", "before_bytes": 10, "after_bytes": 5}))
    sys.exit(cfg.get("pack_rc", 0))
print("error: unknown cache subcommand", file=sys.stderr)
sys.exit(1)
'''


def mock_pionc(d, key=None, key_rc=0, pack_rc=0, pack_ok=True, log=None):
    """A pionc stand-in: `cache key` prints `key` (or fails like an old pionc), `cache pack-ci` logs argv."""
    os.makedirs(d, exist_ok=True)
    with open(os.path.join(d, "mock.py"), "w") as f:
        f.write(MOCK_SRC)
    with open(os.path.join(d, "mock.json"), "w") as f:
        json.dump({"key": key, "key_rc": key_rc, "pack_rc": pack_rc, "pack_ok": pack_ok, "log": log}, f)
    if WIN:
        path = os.path.join(d, "pionc.cmd")
        with open(path, "w", newline="\r\n") as f:
            f.write(f'@"{PY}" "{os.path.join(d, "mock.py")}" %*\n')
    else:
        path = os.path.join(d, "pionc")
        with open(path, "w") as f:
            f.write(f'#!/bin/sh\nexec "{PY}" "{os.path.join(d, "mock.py")}" "$@"\n')
        os.chmod(path, 0o755)
    return path


def logged(path):
    if not os.path.exists(path):
        return []
    with open(path) as f:
        return [json.loads(ln) for ln in f if ln.strip()]


# ---------------------------------------------------------------------------
# Per-commit prebuilt toolchains: scripts/ci-toolchain.py run -> setup-pion `mode: fetch`
# against local servers playing the GitHub REST API, `releases/download/` and the object store
# the downloads redirect to (another origin, like release-assets.githubusercontent.com).
# ---------------------------------------------------------------------------

class MockServer(http.server.ThreadingHTTPServer):
    """Up to ~25 clients connect at once (status: 5 platforms x 4 commits, plus the redirects);
    the default listen backlog of 5 makes macOS refuse the overflow, which turned a published
    platform into `unknown` when the groups ran side by side and the accept loop fell behind."""
    request_queue_size = 128
    daemon_threads = True


def iso(t):
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(t))


class Storage:
    """The object store public downloads redirect to; records every request's headers."""

    def __init__(self, mock):
        self.headers = []
        self.methods = []
        self.faults = {}  # blob id -> "500" | "truncate" | "stall" | "redirect_http"
        store = self

        class H(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, *a):
                pass

            def do_HEAD(self):
                self.do_GET(head=True)

            def do_GET(self, head=False):
                store.headers.append(dict(self.headers))
                store.methods.append(("HEAD" if head else "GET", urllib.parse.urlparse(self.path).path.rsplit("/", 1)[1]))
                if self.headers.get("Authorization"):
                    # Like the real store: credentials next to a signed URL are an error.
                    self.send_response(400)
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return
                aid = int(urllib.parse.urlparse(self.path).path.rsplit("/", 1)[1])
                fault = store.faults.get(aid)
                if fault == "500":
                    self.send_response(500)
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return
                if fault == "redirect_http":  # a further hop to plain HTTP on a non-loopback host
                    self.send_response(302)
                    self.send_header("Location", "http://198.51.100.1/blob/1?sig=SECRETSIGHOP&se=1")
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return
                if fault == "stall":
                    data = mock.blobs.get(aid) or b""
                    self.send_response(200)
                    self.send_header("Content-Length", str(len(data)))
                    self.end_headers()
                    self.wfile.write(data[:100])
                    self.wfile.flush()
                    time.sleep(STORE_STALL_S)  # past the client's per-read timeout
                    self.close_connection = True
                    return
                if fault == "truncate":
                    data = mock.blobs.get(aid) or b""
                    self.send_response(200)
                    self.send_header("Content-Length", str(len(data) + 1000))
                    self.end_headers()
                    self.wfile.write(data[: len(data) // 2])
                    self.close_connection = True
                    return
                data = mock.blobs.get(aid)
                code = 200 if data is not None else 404
                data = data if data is not None else b""
                self.send_response(code)
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                if not head:
                    self.wfile.write(data)

        # Another origin (port) than the API/download server; not `localhost`, which costs Windows
        # clients ~2 s per connection trying ::1 first.
        self.srv = MockServer(("127.0.0.1", 0), H)
        self.srv.daemon_threads = True
        self.url = f"http://127.0.0.1:{self.srv.server_address[1]}"
        threading.Thread(target=self.srv.serve_forever, daemon=True).start()


class MockGitHub:
    """Releases API subset + `/releases/download/<tag>/<name>` (302 to Storage, as GitHub does),
    `/commits`; per-name download faults via `faults`, stalled uploads via `upload_stall`."""

    def __init__(self):
        self.lock = threading.Lock()
        self.releases = {}  # tag -> release dict (+ "assets": {name: asset})
        self.blobs = {}  # asset id -> bytes
        self.extra = {}  # (tag, name) -> bytes served directly (v* tags, tampering, hand-made archives)
        self.faults = {}  # name -> "truncate" | "stall" | "trickle" | "500"
        self.upload_stall = set()
        self.stalled_uploads = 0  # uploads that reached a stall (the case's ready point)
        self.upload_422 = set()  # names whose upload answers 422 without storing anything
        self.upload_hook = None  # optional callable(name) invoked before upload lock
        self.actions = None
        self.api_garbage = False
        self.commits = []
        self.orphan_tags = set()  # tags whose release was deleted (the tag remains)
        self.artifacts = {}  # id -> artifact metadata (GET /actions/artifacts/<id>; the ZIP is blob `zip_blob`)
        self.requests = []  # (method, path, has Authorization)
        self.next_id = 100
        self.clock = 0
        self.stall = threading.Event()
        self.storage = Storage(self)
        mock = self

        class H(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, *a):
                pass

            def send(self, code, body=b"", ctype="application/json", extra=()):
                self.send_response(code)
                self.send_header("Content-Type", ctype)
                self.send_header("Content-Length", str(len(body)))
                for k, v in extra:
                    self.send_header(k, v)
                self.end_headers()
                if self.command != "HEAD":
                    self.wfile.write(body)

            def do_HEAD(self):
                self.do_GET()

            def js(self, code, obj):
                self.send(code, json.dumps(obj).encode())

            def body(self):
                n = int(self.headers.get("Content-Length") or 0)
                return self.rfile.read(n) if n else b""

            def log_req(self, method):
                mock.requests.append((method, self.path, bool(self.headers.get("Authorization"))))

            def do_GET(self):
                self.log_req(self.command)
                u = urllib.parse.urlparse(self.path)
                if mock.api_garbage and u.path.startswith("/api/"):
                    self.wfile.write(b"NOT AN HTTP RESPONSE\r\n\r\n")  # http.client: BadStatusLine
                    self.close_connection = True
                    return
                q = urllib.parse.parse_qs(u.query)
                parts = u.path.strip("/").split("/")
                if parts[:2] == ["o", "r"] and parts[2:4] == ["releases", "download"]:
                    parts = parts[2:]  # <repo-url> = <server>/o/r, as https://github.com/<owner>/<repo>
                if parts[:2] == ["releases", "download"] and len(parts) == 4:
                    return self.download(parts[2], parts[3])
                if parts[:4] == ["api", "repos", "o", "r"]:
                    rest = parts[4:]
                    with mock.lock:
                        if rest == ["commits"]:
                            if "json" not in (self.headers.get("Accept") or ""):
                                return self.js(415, {"message": "Unsupported 'Accept' header"})  # as api.github.com
                            n = int(q.get("per_page", ["30"])[0])
                            return self.js(200, [{"sha": s} for s in mock.commits[:n]])
                        if rest[:2] == ["releases", "tags"]:
                            rel = mock.releases.get(rest[2])
                            return self.js(200, mock.public(rel)) if rel else self.js(404, {"message": "Not Found"})
                        if mock.actions and rest[0] == "actions" and rest[1] != "artifacts":
                            return mock.actions(self, rest[1:], q)
                        if rest[:2] == ["actions", "artifacts"] and len(rest) in (3, 4):
                            art = mock.artifacts.get(rest[2])
                            if art is None:
                                return self.js(404, {"message": "Not Found"})
                            if len(rest) == 3:
                                if not isinstance(art, dict):
                                    return self.js(200, art)
                                return self.js(200, {k: v for k, v in art.items() if k not in ("zip_blob", "location")})
                            if rest[3] == "zip":  # like GitHub: a 302 to the object store on another origin, signed
                                loc = art.get("location") or f"{mock.storage.url}/blob/{art['zip_blob']}?sig=SECRETSIG{art['zip_blob']}&se=1"
                                return self.send(302, b"", extra=[("Location", loc)])
                        if rest[:3] == ["git", "ref", "tags"] and len(rest) == 4:
                            if rest[3] in mock.releases or rest[3] in mock.orphan_tags:
                                return self.js(200, {"ref": "refs/tags/" + rest[3], "object": {"type": "commit", "sha": "0" * 40}})
                            return self.js(404, {"message": "Not Found"})
                        if rest[:1] == ["releases"] and len(rest) == 3 and rest[2] == "assets":
                            rel = next((r for r in mock.releases.values() if str(r["id"]) == rest[1]), None)
                            if not rel:
                                return self.js(404, {})
                            per, page = int(q.get("per_page", ["30"])[0]), int(q.get("page", ["1"])[0])
                            items = sorted(rel["assets"].values(), key=lambda a: a["id"])
                            return self.js(200, items[(page - 1) * per: page * per])
                        if rest[:2] == ["releases", "assets"] and len(rest) == 3:
                            # Like GitHub: a 302 to the object store on another origin.
                            return self.send(302, b"", extra=[("Location", f"{mock.storage.url}/blob/{rest[2]}?sig=x")])
                self.js(404, {"message": "Not Found"})

            def download(self, tag, name):
                with mock.lock:
                    data = mock.extra.get((tag, name))
                    aid = None
                    if data is None:
                        rel = mock.releases.get(tag)
                        a = rel and rel["assets"].get(name)
                        if a and a["state"] == "uploaded":
                            aid, data = a["id"], mock.blobs.get(a["id"])
                    fault = mock.faults.get(name)
                if data is None:
                    return self.send(404, b"Not Found", "text/plain")
                if fault == "500":
                    return self.send(500, b"oops", "text/plain")
                if fault == "redirect_http":  # a hop to plain HTTP on a non-loopback host
                    return self.send(302, b"", extra=[("Location", "http://198.51.100.1/blob/1?sig=x")])
                if fault == "garbage":
                    self.wfile.write(b"NOT AN HTTP RESPONSE\r\n\r\n")  # http.client: BadStatusLine
                    self.close_connection = True
                    return
                if fault in ("truncate", "stall", "trickle"):
                    self.send_response(200)
                    self.send_header("Content-Length", str(len(data) if fault != "trickle" else len(data) * 1000))
                    self.end_headers()
                    if fault == "truncate":
                        self.wfile.write(data[: len(data) // 2])
                    elif fault == "stall":
                        self.wfile.write(data[:100])
                        self.wfile.flush()
                        mock.stall.wait(30)
                    else:  # always some data, never done: only a wall-clock limit ends it
                        for _ in range(3000):
                            if mock.stall.is_set():
                                break
                            try:
                                self.wfile.write(b"x" * 64)
                                self.wfile.flush()
                            except OSError:
                                break
                            mock.stall.wait(0.01)
                    self.close_connection = True
                    return
                if aid is not None:  # like GitHub: a signed object-store URL (the marker must never be logged)
                    return self.send(302, b"", extra=[("Location", f"{mock.storage.url}/blob/{aid}?sig=SECRETSIG{aid}&se=1#frag")])
                self.send(200, data, "application/octet-stream")

            def do_POST(self):
                self.log_req("POST")
                u = urllib.parse.urlparse(self.path)
                parts = u.path.strip("/").split("/")
                data = self.body()
                if parts[:1] == ["upload"] and urllib.parse.parse_qs(u.query)["name"][0] in mock.upload_stall:
                    mock.stalled_uploads += 1
                    mock.stall.wait(30)
                    return
                if parts[:1] == ["upload"] and parts[-1] == "assets" and mock.upload_hook is not None:
                    if not mock.upload_hook(urllib.parse.parse_qs(u.query)["name"][0]):
                        return self.js(500, {"message": "upload barrier failed"})
                with mock.lock:
                    if parts == ["api", "repos", "o", "r", "releases"]:
                        req = json.loads(data)
                        if req["tag_name"] in mock.releases or req["tag_name"] in mock.orphan_tags:
                            return self.js(422, {"message": "Validation Failed", "errors": [{"code": "already_exists"}]})
                        rel = mock.rel(req["tag_name"][len("ci-toolchains-"):], req)
                        return self.js(201, mock.public(rel))
                    if parts[:1] == ["upload"] and parts[-1] == "assets":
                        rel = next((r for r in mock.releases.values() if str(r["id"]) == parts[-2]), None)
                        name = urllib.parse.parse_qs(u.query)["name"][0]
                        if rel is None:
                            return self.js(404, {})
                        if name in rel["assets"] or name in mock.upload_422:
                            return self.js(422, {"message": "Validation Failed", "errors": [{"code": "already_exists"}]})
                        return self.js(201, mock.add_asset(rel, name, data))
                self.js(404, {})

            def do_DELETE(self):
                self.log_req("DELETE")
                parts = urllib.parse.urlparse(self.path).path.strip("/").split("/")
                with mock.lock:
                    if parts[:4] == ["api", "repos", "o", "r"] and parts[4:6] == ["releases", "assets"]:
                        aid = int(parts[6])
                        for rel in mock.releases.values():
                            for n, a in list(rel["assets"].items()):
                                if a["id"] == aid:
                                    del rel["assets"][n]
                                    mock.blobs.pop(aid, None)
                                    mock.deleted.append(n)
                                    return self.send(204)
                        return self.js(404, {})
                self.js(404, {})

        self.deleted = []
        self.srv = MockServer(("127.0.0.1", 0), H)
        self.srv.daemon_threads = True
        self.port = self.srv.server_address[1]
        self.url = f"http://127.0.0.1:{self.port}"
        threading.Thread(target=self.srv.serve_forever, daemon=True).start()

    def new_id(self):
        self.next_id += 1
        return self.next_id

    def add_artifact(self, name, zip_bytes, run_id="777", head_sha=None, expired=False, digest="auto", meta=None, store_fault=None,
                     location=None):
        """An artifact of workflow run `run_id`; returns its ID (a string, as a job output is)."""
        with self.lock:
            aid, bid = self.new_id(), self.new_id()
            self.blobs[bid] = zip_bytes
            overrides = meta
            meta = {"id": aid, "name": name, "expired": expired, "size_in_bytes": len(zip_bytes),
                    "workflow_run": {"id": int(run_id), "head_sha": head_sha}, "zip_blob": bid}
            if digest == "auto":
                meta["digest"] = "sha256:" + hashlib.sha256(zip_bytes).hexdigest()
            elif digest is not None:
                meta["digest"] = digest
            meta.update(overrides or {})
            if store_fault:
                self.storage.faults[bid] = store_fault
            if location:
                meta["location"] = location
            self.artifacts[str(aid)] = meta
            return str(aid)

    def rel(self, rev_or_digit, req=None):
        """The shard release (`ci-toolchains-<digit>`), created as the publisher (or an earlier run) would."""
        tag = "ci-toolchains-" + rev_or_digit[0]
        if tag not in self.releases:
            rid = self.new_id()
            self.releases[tag] = dict(req or {"tag_name": tag, "prerelease": True, "make_latest": "false", "draft": False},
                                      id=rid, assets={}, upload_url=f"{self.url}/upload/repos/o/r/releases/{rid}/assets{{?name,label}}")
        return self.releases[tag]

    def add_asset(self, rel, name, data, state="uploaded", digest=True, created=None):
        self.clock += 1
        aid = self.new_id()
        a = {
            "id": aid,
            "name": name,
            "state": state,
            "size": len(data),
            # Past and increasing: in upload order, all older than now.
            "created_at": iso(created if created is not None else time.time() - 3000 + self.clock),
            "url": f"{self.url}/api/repos/o/r/releases/assets/{aid}",
            "browser_download_url": f"{self.url}/releases/download/{rel['tag_name']}/{name}",
            "digest": ("sha256:" + hashlib.sha256(data).hexdigest()) if digest else None,
        }
        rel["assets"][name] = a
        self.blobs[aid] = data
        return a

    def public(self, rel):
        return {k: v for k, v in rel.items() if k != "assets"} if rel else rel

    def asset(self, name):
        rel = self.releases.get("ci-toolchains-" + name[5])
        return rel and rel["assets"].get(name)

    def blob(self, name):
        a = self.asset(name)
        return a and self.blobs.get(a["id"])

    def writes(self, since=0):
        return [r for r in self.requests[since:] if r[0] in ("POST", "DELETE", "PATCH", "PUT")]

    def close(self):
        self.stall.set()
        for s in (self.srv, self.storage.srv):
            s.shutdown()
            s.server_close()


# The stand-in pionc is Python, run by the job's own interpreter: on POSIX a script with a
# shebang; on Windows a real `pionc.exe` (the console-script launcher that ships with pip's
# distlib, followed by `#!<python>` and a zip holding __main__.py, as pip builds console scripts).
FAKE_PIONC_PY = r'''
import json, os, sys, time
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(sys.argv[0])))
MODE, VERSION, TAG, TARGET = @MODE@, @VERSION@, @TAG@, @TARGET@  # TAG only makes two stand-ins differ in bytes
with open(os.path.join(ROOT, "calls.log"), "a") as f:
    f.write("%s|qbe=%s|rt=%s|cas=%s\n" % (" ".join(sys.argv[1:]), os.environ.get("PION_QBE", ""),
                                         os.environ.get("PION_RT_LIB", ""), os.environ.get("PION_CACHE_DIR", "")))
PIDDIR = os.environ.get("SETUP_PION_TEST_PIDDIR") or ROOT  # outlives the fetch's staging directory
def _win_ctime(handle=None):
    if os.name != "nt":
        return None
    import ctypes
    k = ctypes.WinDLL("kernel32", use_last_error=True)
    k.GetCurrentProcess.argtypes, k.GetCurrentProcess.restype = [], ctypes.c_void_p
    k.GetProcessTimes.argtypes, k.GetProcessTimes.restype = [ctypes.c_void_p] * 5, ctypes.c_int
    h = ctypes.c_void_p(k.GetCurrentProcess() if handle is None else int(handle))
    ct, et, kt, ut = ((ctypes.c_uint32 * 2)() for _ in range(4))
    return ((int(ct[1]) << 32) | int(ct[0])) if k.GetProcessTimes(h, ctypes.byref(ct), ctypes.byref(et), ctypes.byref(kt), ctypes.byref(ut)) else None
def _write_pid(path, pid, handle=None):
    ct = _win_ctime(handle)
    tmp = "%s.tmp.%d" % (path, os.getpid())
    with open(tmp, "w") as f:
        f.write("%d %d" % (pid, ct) if ct is not None else str(pid))
    os.replace(tmp, path)
if MODE == "hang":
    _write_pid(os.path.join(PIDDIR, "hang.pid"), os.getpid())
    time.sleep(60)
    sys.exit(0)
if MODE == "orphan":
    import subprocess
    child = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(60)"], stdout=sys.stdout, stderr=sys.stderr)
    _write_pid(os.path.join(PIDDIR, "orphan.pid"), child.pid, int(child._handle) if os.name == "nt" else None)
    sys.exit(0)
if MODE == "envdump":
    with open(os.path.join(ROOT, "child-env.json"), "w") as f:
        json.dump(dict(os.environ), f)
    sys.exit(1)
a = sys.argv[1:]
if a[:1] == ["--version"]:
    print("note: not JSON")
    print(json.dumps({"version": VERSION, "target": TARGET, "abi_rev": "x"}))
    sys.exit(0)
if a[:1] == ["init"]:
    os.makedirs(a[1], exist_ok=True)
    with open(os.path.join(a[1], "main.pion"), "w") as f:
        f.write("fn main() {}\n")
    sys.exit(0)
if a[:1] == ["run"]:
    sys.exit(3 if not os.path.exists("main.pion") else (1 if MODE == "fail-run" else 0))
if a[:1] == ["build"] and "-o" in a and MODE == "ok":  # the publisher's `--release` build: itself again
    import shutil
    shutil.copyfile(sys.argv[0], a[a.index("-o") + 1])
    os.chmod(a[a.index("-o") + 1], 0o755)
    sys.exit(0)
sys.exit(2)
'''

# The platform this host's fetch tests use (what a fetch here really unpacks and runs).
if WIN:
    _arch = (os.environ.get("RUNNER_ARCH") or ("ARM64" if "arm" in __import__("platform").machine().lower() else "X64")).upper()
    HOST_RUNNER = ("Windows", "ARM64" if _arch == "ARM64" else "X64")
    HOST_PLAT = "windows-arm64" if _arch == "ARM64" else "windows-x86_64"
else:
    HOST_RUNNER, HOST_PLAT = ("Linux", "X64"), "linux-x86_64"
HOST_EXT = ".zip" if HOST_PLAT.startswith("windows-") else ".tar.gz"
EXE = ".exe" if HOST_PLAT.startswith("windows-") else ""


def win_launcher():
    """pip's distlib console-script launcher matching this interpreter."""
    import platform as _p
    from pip._vendor import distlib

    d = os.path.dirname(distlib.__file__)
    names = ("t64-arm.exe", "t64.exe") if "arm" in _p.machine().lower() else ("t64.exe",)
    for n in names:
        if os.path.isfile(os.path.join(d, n)):
            with open(os.path.join(d, n), "rb") as f:
                return f.read()
    raise RuntimeError(f"no distlib launcher {names} in {d}")


# setup-pion-ci.py TOOLCHAIN_TARGETS, written out again: the test pins the table.
TARGETS = {"darwin-arm64": "arm64_apple", "linux-arm64": "arm64", "linux-x86_64": "amd64_sysv",
           "windows-arm64": "arm64_win", "windows-x86_64": "amd64_win"}


def fake_pionc_bytes(mode="ok", version="0.1.0", tag="a", target="amd64_sysv"):
    src = (FAKE_PIONC_PY.replace("@MODE@", repr(mode)).replace("@VERSION@", repr(version)).replace("@TAG@", repr(tag))
           .replace("@TARGET@", repr(target)))
    if not WIN:
        return ("#!" + sys.executable + "\n" + src).encode()
    zbuf = io.BytesIO()
    with zipfile.ZipFile(zbuf, "w") as zf:
        zf.writestr("__main__.py", src)
    py = sys.executable
    shebang = ('#!"%s"\n' % py if " " in py else "#!%s\n" % py).encode()
    return win_launcher() + shebang + zbuf.getvalue()


def write_fake_pionc(path, **kw):
    try:
        data = fake_pionc_bytes(**kw)
    except Exception as e:  # say exactly which step failed when CI is the first to run this
        raise RuntimeError(f"cannot build the stand-in {os.path.basename(path)} for {HOST_PLAT}: {e.__class__.__name__}: {e}")
    write(path, data)
    os.chmod(path, 0o755)
    return path


def toolchain_pkg(top, plat=None, mode="ok", version="0.1.0", tag="a", skip=(), extra=(), target=None, manifest=None):
    """A package in the release layout for `plat` (default: this host's): zip + .exe on Windows;
    the stand-in pionc reports `target` (default: `plat`'s); `manifest` (a dict) becomes
    pion-package.json."""
    plat = plat or HOST_PLAT
    exe = ".exe" if plat.startswith("windows-") else ""
    files = {f"bin/pionc{exe}": (fake_pionc_bytes(mode, version, tag, target or TARGETS[plat]), 0o755), f"bin/qbe{exe}": (b"qbe", 0o755),
             "lib/libpionrt.a": (b"!<arch>\n", 0o644), "lib/libpionrt_simd.a": (b"!<arch>\n", 0o644)}
    if manifest is not None:
        files["pion-package.json"] = (manifest if isinstance(manifest, bytes) else json.dumps(manifest).encode(), 0o644)
    entries = [(f"{top}/{k}", data, mode_) for k, (data, mode_) in files.items() if k not in skip]
    entries += [(n, d, m) for n, d, m in extra]
    if plat.startswith("windows-"):
        buf = io.BytesIO()
        with zipfile.ZipFile(buf, "w") as zf:
            for name, data, mode_ in entries:
                zi = zipfile.ZipInfo(name)
                zi.external_attr = (stat.S_IFREG | mode_) << 16
                zf.writestr(zi, data)
        return buf.getvalue()
    return toolchain_tarball(top, extra=[(n, d, m, tarfile.REGTYPE) for n, d, m in entries], files=False)


def commit_pkg(rev, plat=None, top_rev=None, top_plat=None, manifest="same", **kw):
    """A per-commit package as scripts/ci-toolchain.py publishes it: top directory
    `pion-0.1.0-g<rev12>-<plat>` and pion-package.json naming rev and plat. `top_rev`/`top_plat`
    misname the directory, `manifest` replaces (dict) or drops (None) the manifest."""
    plat = plat or HOST_PLAT
    top = f"pion-0.1.0-g{(top_rev or rev)[:12]}-{top_plat or plat}"
    m = {"commit": rev, "platform": plat, "version": f"0.1.0-g{rev[:12]}"} if manifest == "same" else manifest
    return toolchain_pkg(top, plat=plat, manifest=m, **kw)


_WIN_K32 = None
_WIN_K32_LOCK = threading.Lock()


def _win_k32():
    global _WIN_K32
    with _WIN_K32_LOCK:
        if _WIN_K32 is None:
            k32 = ctypes.WinDLL("kernel32", use_last_error=True)
            k32.GetCurrentProcess.argtypes = []
            k32.GetCurrentProcess.restype = ctypes.c_void_p
            k32.OpenProcess.argtypes = [ctypes.c_uint32, ctypes.c_int, ctypes.c_uint32]
            k32.OpenProcess.restype = ctypes.c_void_p
            k32.GetProcessTimes.argtypes = [ctypes.c_void_p] * 5
            k32.GetProcessTimes.restype = ctypes.c_int
            k32.GetExitCodeProcess.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.c_uint32)]
            k32.GetExitCodeProcess.restype = ctypes.c_int
            k32.CloseHandle.argtypes = [ctypes.c_void_p]
            k32.CloseHandle.restype = ctypes.c_int
            _WIN_K32 = k32
        return _WIN_K32


def win_handle_ctime(handle):
    """64-bit Windows process creation FILETIME for `handle` (or current process when None)."""
    if not WIN:
        return None
    k32 = _win_k32()
    h = ctypes.c_void_p(k32.GetCurrentProcess() if handle is None else int(handle))
    ct, et, kt, ut = ((ctypes.c_uint32 * 2)() for _ in range(4))
    if not k32.GetProcessTimes(h, ctypes.byref(ct), ctypes.byref(et), ctypes.byref(kt), ctypes.byref(ut)):
        return None
    return (int(ct[1]) << 32) | int(ct[0])


def read_pid_file(path):
    """Read `<pid>` or `<pid> <ctime>` from `path`, returning `(pid, ctime)` or None."""
    try:
        with open(path) as f:
            raw = f.read().strip()
    except OSError:
        return None
    if not raw:
        return None
    parts = raw.split()
    return int(parts[0]), (int(parts[1]) if len(parts) > 1 else None)


def alive(pid, ctime=None):
    """Whether process `pid` (optionally pinned to its Windows creation FILETIME `ctime`) still runs."""
    if isinstance(pid, tuple):
        pid, ctime = pid
    if WIN:
        k32 = _win_k32()
        h = k32.OpenProcess(0x1000, 0, int(pid))  # PROCESS_QUERY_LIMITED_INFORMATION
        if not h:
            err = ctypes.get_last_error()
            if err == 5 and ctime is None:  # ERROR_ACCESS_DENIED without creation time: fall back
                r = subprocess.run(["tasklist", "/FI", f"PID eq {pid}", "/NH"], capture_output=True, text=True)
                return str(pid) in r.stdout
            return False
        try:
            code = ctypes.c_uint32(0)
            if not k32.GetExitCodeProcess(ctypes.c_void_p(h), ctypes.byref(code)) or code.value != 259:
                return False
            if ctime is not None:
                actual = win_handle_ctime(h)
                if actual is not None and actual != ctime:
                    return False
            return True
        finally:
            k32.CloseHandle(ctypes.c_void_p(h))
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    try:  # a zombie (killed, not yet reaped by its parent) is gone for our purpose
        with open(f"/proc/{pid}/stat") as f:
            return f.read().split(")")[-1].split()[0] != "Z"
    except OSError:
        return True


UNTIL_REACHED_CAP_S = 64


def until_reached(name, run, reached, first):
    """A watchdog case that must not race the start-up of what it stops: run(deadline_s) with a
    deadline doubled from `first` (never past UNTIL_REACHED_CAP_S) until reached(result) says the
    process got to the point the case is about (a stand-in wrote its ready marker, the stalled
    request arrived) before the deadline fired. On a slow machine this costs a longer deadline,
    never a false failure; the assertions then judge behaviour, with time bounds relative to the
    deadline used. Never reaching it, even at the cap, is a failure `<name>.reached` (returns
    None): a process that cannot get there must not pass some other way."""
    d = first
    while True:
        res = run(d)
        if reached(res):
            check(f"{name}.reached", True)
            return res, d
        if d >= UNTIL_REACHED_CAP_S:
            check(f"{name}.reached", False, f"not reached with a {d} s deadline (doubled from {first} s)")
            return None, d
        d = min(d * 2, UNTIL_REACHED_CAP_S)


def gone_within(proc_id, seconds=5.0):
    end = time.time() + seconds
    while time.time() < end:
        if not alive(proc_id):
            return True
        time.sleep(0.1)
    return not alive(proc_id)


def toolchain_tarball(top, run_rc=0, extra=None, skip=(), files=True):
    """A POSIX package (tar.gz) with the stand-in pionc; `files=False`: only `extra` entries."""
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w:gz") as tf:
        def add(name, data, mode=0o644, kind=tarfile.REGTYPE):
            ti = tarfile.TarInfo(name)
            ti.size = len(data)
            ti.mode = mode
            ti.type = kind
            tf.addfile(ti, io.BytesIO(data))
        for d in (top, f"{top}/bin", f"{top}/lib"):
            ti = tarfile.TarInfo(d)
            ti.type = tarfile.DIRTYPE
            ti.mode = 0o755
            tf.addfile(ti)
        if files:
            fl = {"bin/pionc": (b"#!/bin/false\nplaceholder pionc %d\n" % run_rc, 0o755),
                  "bin/qbe": (b"qbe", 0o755), "lib/libpionrt.a": (b"!<arch>\n", 0o644), "lib/libpionrt_simd.a": (b"!<arch>\n", 0o644)}
            for rel_name, (data, mode) in fl.items():
                if rel_name not in skip:
                    add(f"{top}/{rel_name}", data, mode)
        for name, data, mode, kind in extra or ():
            add(name, data, mode, kind)
    return buf.getvalue()


_RELABEL = {}


def relabel(data, rev, plat="linux-x86_64", target=None, mode="ok", skip=()):
    """`data` (a toolchain tarball) as the package of `rev` for `plat`: top directory
    `pion-0.1.0-g<rev12>-<plat>` and a pion-package.json naming `rev` / `plat` / that version, as
    `run` builds it and the fetch requires, its bin/pionc a stand-in reporting 0.1.0 and `target`
    (default: `plat`'s, as the publisher's and the fetch's self-test require); deterministic
    (fixed gzip and tar times)."""
    key = (hashlib.sha256(data).hexdigest(), rev, plat, target, mode, tuple(skip))
    if key not in _RELABEL:
        import gzip

        buf = io.BytesIO()
        with tarfile.open(fileobj=io.BytesIO(data)) as tin, gzip.GzipFile(fileobj=buf, mode="wb", mtime=0) as gz, \
                tarfile.open(fileobj=gz, mode="w") as tout:
            members = [m_ for m_ in tin.getmembers() if not m_.name.endswith("/pion-package.json")]
            old = members[0].name.split("/")[0]
            top = f"pion-0.1.0-g{rev[:12]}-{plat}"
            pionc = fake_pionc_bytes(mode=mode, target=target or TARGETS[plat])
            for m_ in members:
                m_.mtime = 0
                m_.name = top + m_.name[len(old):]
                if m_.name[len(top) + 1:] in skip:
                    continue
                if m_.name == f"{top}/bin/pionc":
                    m_.size = len(pionc)
                    tout.addfile(m_, io.BytesIO(pionc))
                    continue
                tout.addfile(m_, tin.extractfile(m_) if m_.isfile() else None)
            mj = json.dumps({"commit": rev, "platform": plat, "version": "0.1.0-g" + rev[:12]}).encode()
            ti = tarfile.TarInfo(f"{top}/pion-package.json")
            ti.size, ti.mode, ti.mtime = len(mj), 0o644, 0
            tout.addfile(ti, io.BytesIO(mj))
        _RELABEL[key] = buf.getvalue()
    return _RELABEL[key]


def sha_line(data, name):
    return f"{hashlib.sha256(data).hexdigest()}  {name}\n".encode()


# Time checks are wide backstops only (a run that hangs instead of being cut): what is asserted is
# the behaviour (killed by the watchdog / timed out, process tree gone, a miss). Fixed tight
# wall-clock limits flake on loaded CI runners.
BACKSTOP_S = 30

GIT_SPY = {}  # "bin": a directory whose `git` fails and leaves calls.log when anything runs it


def spy_path():
    return GIT_SPY["bin"] + os.pathsep + os.environ.get("PATH", "") if GIT_SPY else os.environ.get("PATH", "")


def publisher_env(plat_env=("Linux", "X64"), **extra):
    e = {k: v for k, v in os.environ.items() if not k.startswith(("GITHUB_", "RUNNER_", "JOB_START", "GH_", "PION_TOOLCHAIN"))}
    e.update({"GH_TOKEN": "test-token", "RUNNER_OS": plat_env[0], "RUNNER_ARCH": plat_env[1], "PATH": spy_path()})
    e.update(extra)
    return e


class Pub:
    """What publish() saw: the two CI steps' combined output and exit code (the stage's when it
    failed), and argv[0] of every process each of them started."""

    def __init__(self, stage, pub, stage_children, children, own):
        self.stage, self.pub = stage, pub
        self.stdout = stage.stdout + (pub.stdout if pub else "")
        self.stderr = stage.stderr + (pub.stderr if pub else "")
        self.returncode = stage.returncode if stage.returncode != 0 or pub is None else pub.returncode
        self.stage_children, self.children, self.own = stage_children, children, own


def stage_dir(tmp, rev, plat_env, data, label=True, extra_env=None, extra_args=()):
    """`ci-toolchain.py stage` on a main push in a checkout whose HEAD is `rev`, with the
    `--release` build and package-release.sh stood in for: the package it builds is `data`
    (relabelled as rev's package for the platform unless label=False). Returns (work dir,
    publisher path, the stage's CompletedProcess, its children, its own binaries)."""
    plat = {("Linux", "X64"): "linux-x86_64", ("Linux", "ARM64"): "linux-arm64"}[plat_env]
    data = relabel(data, rev, plat) if label else data
    work = tempfile.mkdtemp(dir=tmp, prefix="run-")
    publisher, _ = pub_repo(work, rev)
    write(os.path.join(work, "pkg.bin"), data)
    # POSIX only (this group does not run on Windows): a sh stand-in, cheaper than a Python one.
    pionc = os.path.join(work, "tc", "bin", "pionc")
    write(pionc, FAKE_RELEASE_PIONC)
    os.chmod(pionc, 0o755)
    for need in ("qbe", "libpionrt.a", "libpionrt_cli.a"):
        write(os.path.join(work, "out", need))
    audit = os.path.join(work, "stage-children.log")
    argv = [PY, "-c", AUDIT_BOOT, audit, publisher, "stage", "--pionc", pionc, "--out-dir", os.path.join(work, "out"),
            "--dist", os.path.join(work, "dist"), *extra_args]
    env = publisher_env(plat_env, GITHUB_EVENT_NAME="push", GITHUB_REF="refs/heads/main", GITHUB_SHA=rev, FAKE_PKG=os.path.join(work, "pkg.bin"),
                        FAKE_PKG_NAME=f"pion-0.1.0-g{rev[:12]}-{plat}.tar.gz")
    env.update(extra_env or {})
    r = py_run(argv, env=env, timeout=90)
    return work, publisher, r, read_lines(audit), {pionc, os.path.join(work, "out", "pionc_release")}


def zip_of(entries):
    """A ZIP as upload-artifact makes one: (name, data[, unix mode]) entries, deflated."""
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w", zipfile.ZIP_DEFLATED) as zf:
        for e in entries:
            zi = zipfile.ZipInfo(e[0])
            zi.external_attr = (e[2] if len(e) > 2 else (stat.S_IFREG | 0o644)) << 16
            zi.compress_type = zipfile.ZIP_DEFLATED
            zf.writestr(zi, e[1])
    return buf.getvalue()


def stage_zip(work):
    """The artifact its bootstrap job uploads: the stage directory's files at the ZIP's root."""
    d = os.path.join(work, "dist")
    return zip_of([(n, open(os.path.join(d, n), "rb").read()) for n in sorted(os.listdir(d))])


PUBLISH_RUN_ID = "777"


def run_publish(work, publisher, mock, rev, plat_env=("Linux", "X64"), keep=None, extra_env=None, extra_args=(), artifacts=None):
    """`ci-toolchain.py publish` as toolchain-publish runs it on a main push (GITHUB_SHA = `rev`,
    the checkout's HEAD; GITHUB_RUN_ID = PUBLISH_RUN_ID), taking each platform's package by the
    artifact ID in `artifacts` ({platform: id}; default: `work`'s stage uploaded for the platform
    of `plat_env`). Returns (CompletedProcess, argv[0] of every process it started)."""
    if artifacts is None:
        plat = {("Linux", "X64"): "linux-x86_64", ("Linux", "ARM64"): "linux-arm64"}[plat_env]
        artifacts = {plat: mock.add_artifact("toolchain-" + plat, stage_zip(work), head_sha=rev)}
    audit = os.path.join(work, "publish-children.log")
    argv = [PY, "-c", AUDIT_BOOT, audit, publisher, "publish", "--repo", "o/r", "--api", mock.url + "/api"]
    if keep:
        argv += ["--keep", str(keep)]
    argv += list(extra_args)
    extra = dict(GITHUB_EVENT_NAME="push", GITHUB_REF="refs/heads/main", GITHUB_SHA=rev, GITHUB_RUN_ID=PUBLISH_RUN_ID)
    extra.update({"PION_TOOLCHAIN_ARTIFACT_" + p.upper().replace("-", "_"): v for p, v in artifacts.items()})
    extra.update(extra_env or {})
    env = publisher_env(plat_env, **extra)
    r = py_run(argv, env=env, timeout=90)
    return r, read_lines(audit)


def publish(tmp, mock, rev, plat_env, data, keep=None, extra_env=None, label=True, extra_args=()):
    """Both CI steps, as `main` push CI runs them: `stage` in the (read-only) bootstrap job, then
    `publish` of its --dist in toolchain-publish. Everything but the stood-in build is real."""
    plat = {("Linux", "X64"): "linux-x86_64", ("Linux", "ARM64"): "linux-arm64"}[plat_env]
    name = f"pion-{rev}-{plat}.tar.gz"
    work, publisher, st, st_children, own = stage_dir(tmp, rev, plat_env, data, label, extra_env, extra_args)
    pub, children = (None, [])
    if st.returncode == 0:
        pub, children = run_publish(work, publisher, mock, rev, plat_env, keep, extra_env)
    return Pub(st, pub, st_children, children, own), name


def fetch(tmp, inputs, **env_extra):
    env_extra.setdefault("RUNNER_OS", HOST_RUNNER[0])
    env_extra.setdefault("RUNNER_ARCH", HOST_RUNNER[1])
    env_extra.setdefault("PATH", spy_path())
    base = {"repo-url": env_extra.pop("_URL", ""), "fetch-timeout-s": "10", "self-test-timeout-s": "20"}
    base.update(inputs)
    return Run(tmp, "fetch", env_extra, base)


FAKE_PACKAGE_RELEASE = b"""#!/bin/sh
# Test stand-in for scripts/package-release.sh: "packages" $FAKE_PKG as $FAKE_PKG_NAME in $1.
[ -n "$FAKE_PKG" ] || { echo "package-release stand-in: no FAKE_PKG" >&2; exit 1; }
mkdir -p "$1" && cp "$FAKE_PKG" "$1/$FAKE_PKG_NAME"
"""


# Runs the publisher (argv[2:]) with an audit hook that logs argv[0] of every child process it
# starts (argv[1]: the log), flushed at once (the watchdog leaves with os._exit).
AUDIT_BOOT = r"""
import os, runpy, sys
log = sys.argv[1]
def hook(event, args):
    if event == "subprocess.Popen":
        with open(log, "a") as f:
            f.write(str(list(args[1])[0] if not isinstance(args[1], (str, bytes)) else args[1]) + "\n")
    elif event in ("os.posix_spawn", "os.exec", "os.system", "os.spawn", "os.fork", "os.forkpty", "os.startfile", "os.popen"):
        with open(log, "a") as f:
            f.write(event + "\n")
sys.addaudithook(hook)
sys.argv = sys.argv[2:]
runpy.run_path(sys.argv[0], run_name="__main__")
"""


FAKE_RELEASE_PIONC = b"""#!/bin/sh
# Test stand-in for the bootstrapped pionc as `run` uses it: the `--release` build copies itself.
case "$1" in
  build) while [ $# -gt 1 ]; do [ "$1" = -o ] && { cp "$0" "$2"; chmod 755 "$2"; exit 0; }; shift; done; exit 2 ;;
  --version) echo '{"version":"0.1.0","target":"amd64_sysv"}' ;;
  *) exit 2 ;;
esac
"""


def pub_repo(tmp, rev="9e" * 20):
    """A throwaway checkout holding copies of the publisher and the action script (and a
    package-release.sh stand-in), its HEAD written as actions/checkout leaves it (detached, the
    SHA in .git/HEAD; no git needed): `run` builds only the checked-out commit, and the tests
    must not depend on where this script runs from (a CI checkout, a tarball, a synced mirror
    without .git)."""
    root = os.path.join(tmp, "pub-repo")
    for src, rel in ((PUBLISHER, "scripts/ci-toolchain.py"), (SCRIPT, ".github/actions/setup-pion/setup-pion-ci.py"),
                     (os.path.join(REPO, "scripts", "build-pionc-release.sh"), "scripts/build-pionc-release.sh")):
        os.makedirs(os.path.dirname(os.path.join(root, rel)), exist_ok=True)
        shutil.copyfile(src, os.path.join(root, rel))
    write(os.path.join(root, "scripts", "package-release.sh"), FAKE_PACKAGE_RELEASE)
    write(os.path.join(root, ".git", "HEAD"), (rev + "\n").encode())
    return os.path.join(root, "scripts", "ci-toolchain.py"), rev


def remove_tree_tests(tmp):
    """setup-pion-ci.py remove_tree: read-only entries are deleted too (zip members on Windows),
    and a directory that cannot be deleted is reported (path, errno, winerror), never silently."""
    m = load_module(SCRIPT, "setup_pion_rm")
    d = os.path.join(tmp, "rm-ro")
    write(os.path.join(d, "bin", "pionc" + EXE), b"x")
    os.chmod(os.path.join(d, "bin", "pionc" + EXE), stat.S_IREAD)
    if not WIN:
        os.chmod(os.path.join(d, "bin"), stat.S_IREAD | stat.S_IEXEC)  # POSIX: entries of a read-only directory
    try:
        why = m.remove_tree(d, "test directory")
    except Exception as e:
        why = f"raised {e!r}"
    if WIN is False and os.path.exists(d):
        os.chmod(os.path.join(d, "bin"), 0o755)  # let the section's own cleanup remove it
    check("tc.remove_tree.read_only", why == "" and not os.path.exists(d), why)

    class Stuck:
        @staticmethod
        def rmtree(path, **kw):
            e = PermissionError(13, "in use", os.path.join(path, "bin", "pionc.exe"))
            e.winerror = 32
            raise e

    d2 = os.path.join(tmp, "rm-stuck")
    write(os.path.join(d2, "f"))
    m.shutil, m.time = Stuck, type("T", (), {"sleep": staticmethod(lambda s: None), "monotonic": staticmethod(time.monotonic)})
    buf = io.StringIO()
    import contextlib
    with contextlib.redirect_stdout(buf):
        try:
            why = m.remove_tree(d2, "fetch staging directory")
        except Exception as e:  # must report, not raise
            why = f"raised {e!r}"
    check("tc.remove_tree.reports", d2 in why and "errno=13" in why and "winerror=32" in why and "pionc.exe" in why
          and "::warning title=setup-pion: leftover directory::" in buf.getvalue(), (why, buf.getvalue()))


def gate_tests(tmp):
    """toolchain_gate against a throwaway git history (needs git; not in the Windows subset)."""
    git = shutil.which("git")
    if not git:
        return
    repo = os.path.join(tmp, "gate-repo")
    os.makedirs(repo)

    def g(*a):
        return subprocess.run([git, "-C", repo, "-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false", *a],
                              capture_output=True, text=True, check=True).stdout.strip()

    g("init", "-q")
    write(os.path.join(repo, "a.txt"), b"1")
    write(os.path.join(repo, "scripts", "ci-toolchain.py"), b"1")
    g("add", "-A"); g("commit", "-q", "-m", "c1"); c1 = g("rev-parse", "HEAD")
    write(os.path.join(repo, "a.txt"), b"2")
    g("commit", "-q", "-am", "c2"); c2 = g("rev-parse", "HEAD")
    write(os.path.join(repo, "scripts", "ci-toolchain.py"), b"2")
    g("commit", "-q", "-am", "c3"); c3 = g("rev-parse", "HEAD")
    # c4: the input moved out of the set (one file deleted, one added): still a change to it.
    g("mv", "scripts/ci-toolchain.py", "scripts/moved.py")
    g("commit", "-q", "-m", "c4"); c4 = g("rev-parse", "HEAD")
    # c5: a new file under an input directory whose name git would quote or a line split would cut.
    # c6 comes after c5 (below): only docs/ci-template.md changes.
    odd = ".github/actions/setup-pion/odd na\u00efve\nname.txt" if not WIN else ".github/actions/setup-pion/odd na\u00efve name.txt"
    write(os.path.join(repo, *odd.split("/")), b"x")
    g("add", "-A"); g("commit", "-q", "-m", "c5"); c5 = g("rev-parse", "HEAD")
    write(os.path.join(repo, "docs", "ci-template.md"), b"budget")
    g("add", "-A"); g("commit", "-q", "-m", "c6"); c6 = g("rev-parse", "HEAD")

    def gate(head, ev, payload, windows=False):
        g("checkout", "-q", "--detach", head)
        pp = os.path.join(tmp, "event.json")
        write(pp, json.dumps(payload).encode())
        return toolchain_gate(repo, {"GITHUB_EVENT_NAME": ev, "GITHUB_EVENT_PATH": pp}, windows)

    for label, (head, ev, payload, want) in {
        "push_unrelated": (c2, "push", {"before": c1}, False),
        "push_related": (c3, "push", {"before": c2}, True),
        "pr_related": (c3, "pull_request", {"pull_request": {"base": {"sha": c1}}}, True),
        "pr_unrelated": (c2, "pull_request", {"pull_request": {"base": {"sha": c1}}}, False),
        "rename_out_of_set": (c4, "push", {"before": c3}, True),
        "odd_file_name": (c5, "push", {"before": c4}, True),
        "merge_group_related": (c3, "merge_group", {"merge_group": {"base_sha": c2, "head_sha": c3}}, True),
        "merge_group_unrelated": (c2, "merge_group", {"merge_group": {"base_sha": c1, "head_sha": c2}}, False),
        "new_branch": (c2, "push", {"before": "0" * 40}, True),
        "dispatch": (c2, "workflow_dispatch", {}, True),
        "unknown_base": (c2, "push", {"before": "f" * 40}, True),  # not in the repo, no origin: run
    }.items():
        run, why = gate(head, ev, payload)
        check(f"tc.gate.{label}", run is want, why)
    run, why = toolchain_gate(repo, {})
    check("tc.gate.outside_actions", run is True, why)
    # A docs-only change runs the full section (Linux) but not the Windows subset; a change to
    # an input of both still runs the subset.
    full, wsub, wrel = gate(c6, "pull_request", {"pull_request": {"base": {"sha": c5}}}), \
        gate(c6, "pull_request", {"pull_request": {"base": {"sha": c5}}}, windows=True), \
        gate(c3, "push", {"before": c2}, windows=True)
    check("tc.gate.docs_only_linux_not_windows", full[0] is True and wsub[0] is False and wrel[0] is True, (full, wsub, wrel))
    # The gate's own time is not counted in PION_SETUP_TEST_DEADLINE_S: a 3 s gate under a 1.5 s
    # deadline that decides "skip" exits 0 (counted, the deadline would fire in the middle of it).
    if subprocess.run([git, "-C", REPO, "rev-parse", "--verify", "-q", "HEAD"], capture_output=True).returncode == 0:
        pp = os.path.join(tmp, "event-head.json")
        write(pp, json.dumps({"before": subprocess.run([git, "-C", REPO, "rev-parse", "HEAD"], capture_output=True, text=True).stdout.strip()}).encode())
        e = dict(os.environ, GITHUB_EVENT_NAME="push", GITHUB_EVENT_PATH=pp, PION_SETUP_TEST_ONLY="toolchain-windows",
                 PION_SETUP_TEST_DEADLINE_S="1.5", PION_SETUP_TEST_GATE_DELAY_S="3")
        rd = subprocess.run(["sh", os.path.join(REPO, "scripts", "test-setup-pion-ci.sh")], env=e, capture_output=True, text=True, timeout=60)
        check("tc.gate.not_in_deadline", rd.returncode == 0 and "skipped: no toolchain-related change" in rd.stdout
              and "exceeded PION_SETUP_TEST_DEADLINE_S" not in rd.stderr, rd.stdout + rd.stderr)
    run, why = toolchain_gate(repo, {"GITHUB_EVENT_NAME": "push", "GITHUB_EVENT_PATH": os.path.join(tmp, "missing.json")})
    check("tc.gate.no_payload", run is True, why)
    check("tc.gate.skip_names_base", "no toolchain-related change since " + c1[:12] in gate(c2, "push", {"before": c1})[1], c1)


def guard_tests(tmp):
    """setup-pion-ci.py ChildGuard / Watchdog, shared by the fetch and the publisher (all hosts,
    Windows included). Test hooks are monkeypatches of this process's own module copy only."""
    m = load_module(SCRIPT, "setup_pion_guard")
    # 1. A deadline between a child's start and its registration: start + register are one step,
    #    so stop() waits for it and kills the child; after stop() nothing starts.
    g = m.ChildGuard()
    started = threading.Event()
    real = m.popen_group

    def barrier_popen(argv, **kw):
        p = real(argv, **kw)
        started.set()
        time.sleep(0.5)  # the window a watchdog could fall into
        return p

    m.popen_group = barrier_popen
    box = {}

    def start():
        try:
            box["p"] = g.spawn([sys.executable, "-c", "import time; time.sleep(60)"], stdin=subprocess.DEVNULL)
        except OSError as e:
            box["e"] = e

    t = threading.Thread(target=start)
    t.start()
    started.wait(20)
    g.stop(5)
    t.join(20)
    m.popen_group = real
    p = box.get("p")
    check("tc.guard.stop_kills_child_started_in_the_window", p is not None and p.poll() is not None, (box, p and p.poll()))
    if p is not None and p.poll() is None:
        m.kill_tree(p)
    try:
        g.spawn([sys.executable, "-c", "pass"])
        refused = False
    except OSError:
        refused = True
    check("tc.guard.no_start_after_stop", refused, "spawn after stop() was allowed")

    # 2. At the deadline the miss is reported first; a cleanup stuck on a slow filesystem gets only
    #    the grace window, then the process exits anyway.
    script = os.path.join(tmp, "slow-cleanup.py")
    write(script, (r"""
import importlib.util, sys, time
spec = importlib.util.spec_from_file_location("sp", sys.argv[1])
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
m.remove_tree = lambda path, what: time.sleep(20)  # a stuck filesystem
t0 = time.time()
w = m.Watchdog(lambda: print("MISS %.3f" % (time.time() - t0), flush=True), 0, grace_s=0.5)
w.cleanup[sys.argv[2]] = "fetch staging directory"
print("ARMED %.6f" % t0, flush=True)
w.arm(0.15)
time.sleep(60)
""").encode())
    r = subprocess.run([sys.executable, script, SCRIPT, os.path.join(tmp, "nowhere")], capture_output=True, text=True, timeout=60)
    end = time.time()
    armed = re.search(r"ARMED ([0-9.]+)", r.stdout)
    miss = re.search(r"MISS ([0-9.]+)", r.stdout)
    total = end - float(armed.group(1)) if armed else None
    check("tc.watchdog.reports_before_cleanup", miss is not None and float(miss.group(1)) < 0.15 + 5, r.stdout + r.stderr)
    check("tc.watchdog.cleanup_window_bounded", r.returncode == 0 and total is not None and total < 0.15 + 0.5 + 5, (total, r.stdout + r.stderr))

    # 3. A process creation that hangs holds the guard's lock: the deadline still reports. A
    #    handshake, not a clock: the stuck creation is released only by the report itself (or,
    #    were the report held behind it, by a 20 s cap, which the check tells apart); the child,
    #    once created, is killed rather than left running.
    script2 = os.path.join(tmp, "slow-spawn.py")
    pidf = os.path.join(tmp, "slow-spawn.pid")
    write(script2, (r"""
import importlib.util, os, sys, time
spec = importlib.util.spec_from_file_location("sp", sys.argv[1])
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
import threading
real = m.popen_group
reported = threading.Event()
def slow(argv, **kw):
    # A hung CreateProcess / fork, until the deadline has been reported.
    print("RELEASED_BY_REPORT" if reported.wait(20) else "RELEASED_BY_CAP", flush=True)
    p = real(argv, **kw)
    ct = None
    if os.name == "nt":
        import ctypes
        k = ctypes.WinDLL("kernel32", use_last_error=True)
        k.GetProcessTimes.argtypes, k.GetProcessTimes.restype = [ctypes.c_void_p] * 5, ctypes.c_int
        a, b, c, d = ((ctypes.c_uint32 * 2)() for _ in range(4))
        if k.GetProcessTimes(ctypes.c_void_p(int(p._handle)), ctypes.byref(a), ctypes.byref(b), ctypes.byref(c), ctypes.byref(d)):
            ct = (int(a[1]) << 32) | int(a[0])
    tmp_p = sys.argv[2] + ".tmp"
    with open(tmp_p, "w") as f:
        f.write("%d %d" % (p.pid, ct) if ct is not None else str(p.pid))
    os.replace(tmp_p, sys.argv[2])
    return p
m.popen_group = slow
t0 = time.time()
def report():
    print("MISS %.3f" % (time.time() - t0), flush=True)
    reported.set()
w = m.Watchdog(report, 0, grace_s=8)
w.arm(0.15)
try:
    w.guard.spawn([sys.executable, "-c", "import time; time.sleep(60)"])
    print("SPAWNED", flush=True)
except OSError as e:
    print("REFUSED", e, flush=True)
time.sleep(60)
""").encode())
    r2 = subprocess.run([sys.executable, script2, SCRIPT, pidf], capture_output=True, text=True, timeout=60)
    miss2 = re.search(r"MISS ([0-9.]+)", r2.stdout)
    check("tc.watchdog.report_not_held_by_stuck_spawn", miss2 is not None and "RELEASED_BY_REPORT" in r2.stdout, r2.stdout + r2.stderr)
    cpid = read_pid_file(pidf)
    check("tc.watchdog.late_child_killed", cpid is None or gone_within(cpid), f"child {cpid} of a creation that finished after the deadline survived")


def head_rev_tests(tmp):
    """The publisher reads the checked-out commit from .git itself (Windows runners have no git
    on PATH): every layout actions/checkout or a worktree leaves, and a failure on anything else."""
    ct = load_module(PUBLISHER, "ci_toolchain_head")
    shas = ["%040x" % (0x1111 * (i + 1)) for i in range(8)]

    def repo(name, files):
        root = os.path.join(tmp, "heads", name)
        for rel, data in files.items():
            write(os.path.join(root, *rel.split("/")), data.encode())
        os.makedirs(root, exist_ok=True)
        return root

    def got(root):
        try:
            return ct.head_rev(root)
        except ct.Fail as e:
            return "Fail: " + str(e)

    main = repo("main", {".git/HEAD": "ref: refs/heads/feat\n", ".git/refs/heads/feat": shas[4] + "\n",
                         ".git/worktrees/w/HEAD": "ref: refs/heads/feat\n", ".git/worktrees/w/commondir": "../..\n",
                         ".git/worktrees/w2/HEAD": shas[5] + "\n"})
    cases = (
        ("detached", repo("detached", {".git/HEAD": shas[0] + "\n"}), shas[0]),
        ("detached_upper", repo("upper", {".git/HEAD": shas[1].upper() + "\n"}), shas[1]),
        ("loose_ref", repo("loose", {".git/HEAD": "ref: refs/heads/main\n", ".git/refs/heads/main": shas[2] + "\n"}), shas[2]),
        ("packed_ref", repo("packed", {".git/HEAD": "ref: refs/heads/rel\n", ".git/packed-refs":
                                       f"# pack-refs with: peeled fully-peeled sorted \n{shas[7]} refs/heads/other\n{shas[3]} refs/heads/rel\n^{shas[6]}\n"}), shas[3]),
        ("worktree_commondir", repo("wt", {".git": "gitdir: " + os.path.join(main, ".git", "worktrees", "w") + "\n"}), shas[4]),
        ("worktree_relative", repo("wt2", {".git": "gitdir: ../main/.git/worktrees/w2\n"}), shas[5]),
    )
    for label, root, want in cases:
        r = got(root)
        check(f"tc.head.{label}", r == want, r)
    for label, files in (("missing_head", {".git/config": ""}), ("garbage", {".git/HEAD": "garbage\n"}),
                         ("short_sha", {".git/HEAD": shas[0][:12] + "\n"}), ("dangling_ref", {".git/HEAD": "ref: refs/heads/none\n"}),
                         ("no_git", {"README": ""}), ("bad_gitdir_file", {".git": "not a gitdir line\n"}),
                         # a loose ref that is itself symbolic is refused, never "resolved" to a stale packed value
                         ("nested_symbolic_ref", {".git/HEAD": "ref: refs/heads/a\n", ".git/refs/heads/a": "ref: refs/heads/b\n",
                                                  ".git/packed-refs": f"{shas[2]} refs/heads/a\n{shas[3]} refs/heads/b\n"})):
        r = got(repo("bad-" + label, files))
        check(f"tc.head.{label}_fails", r.startswith("Fail: "), r)


def read_lines(path):
    return open(path).read().splitlines() if os.path.exists(path) else []


def load_module(path, name):
    import importlib.util

    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def load_setup_module():
    return load_module(SCRIPT, "setup_pion_ci")


def reuse_tests(tmp, mock):
    """A main push discovers one queue run. The publisher verifies it again from scratch."""
    rev = "cd" * 20
    branch = "gh-readonly-queue/main/pr-1-" + "a" * 40
    queue = dict(id=700, head_sha=rev, workflow_id=42, head_branch=branch, event="merge_group",
                 status="completed", conclusion="success")
    ref = "refs/heads/main"
    pub, _ = pub_repo(tmp, rev)
    # A real stage hand-off from the queue, with the same stand-in compiler as the push tests.
    out = os.path.join(tmp, "stage-outputs")
    work, _, stage, _, _ = stage_dir(tmp, rev, ("Linux", "X64"), commit_pkg(rev, "linux-x86_64"),
                                    extra_env=dict(GITHUB_EVENT_NAME="merge_group", GITHUB_REF="refs/heads/" + branch, GITHUB_OUTPUT=out))
    check("tc.queue.stage", stage.returncode == 0 and read_kv(out).get("handoff") == "true", stage.stdout + stage.stderr)
    denied, children = run_publish(tmp, pub, mock, rev, artifacts={}, extra_env=dict(
        GITHUB_EVENT_NAME="merge_group", GITHUB_REF="refs/heads/" + branch))
    check("tc.queue.no_publish", denied.returncode == 0 and "not publishing:" in denied.stdout
          and not children and not mock.requests, denied.stdout + denied.stderr)

    prefixes = ["cross-zig-0.17.1-linux-" + lane + "-v5-" + "a"*64 + "-" for lane in ("x64-e2e", "arm64-prep")]
    wasmi = "wasm-plugin-wasmi-linux-x64-" + "b"*64
    prefixes.append(wasmi)
    msys2 = ["msys2-ucrt64-v1-gcc", "msys2-clangarm64-v1-clang"]
    qbe = "qbe-darwin-arm64-v1-" + "c"*64 + "-"
    qbe_win = "qbe-windows-x86_64-v1-" + "e"*64 + "-"
    qbe_win_arm64 = "qbe-windows-arm64-v1-" + "9"*64 + "-"
    san = ["qbe-san-linux-" + arch + "-v1-" + c*64 + "-" for arch, c in (("x86_64", "6"), ("arm64", "7"))]
    prefixes.extend(msys2 + [qbe, qbe_win, qbe_win_arm64] + san)
    exact = [wasmi] + msys2
    # Newest first. A partial entry and a longer exact key cannot hide the usable entries.
    caches = {p: [p + "part-" + "0"*16, p + "full-" + "1"*16] for p in prefixes[:2]}
    caches.update({k: [k + "-newer", k] for k in exact})
    caches[qbe] = [qbe + "2"*16, qbe + "1"*16]
    caches[qbe_win] = [qbe_win + "2"*16, qbe_win + "1"*16]
    caches[qbe_win_arm64] = [qbe_win_arm64 + "2"*16, qbe_win_arm64 + "1"*16]
    caches.update({k: [k + "2"*16, k + "1"*16] for k in san})
    ids, files = {}, {}
    for plat in TARGETS:
        name = f"pion-{rev}-{plat}" + (".zip" if plat.startswith("windows-") else ".tar.gz")
        pkg = commit_pkg(rev, plat)
        blob = stage_zip(work) if plat == "linux-x86_64" else zip_of([(name, pkg), (name + ".sha256", sha_line(pkg, name))])
        ids[plat] = mock.add_artifact("toolchain-" + plat, blob, run_id="700", head_sha=rev)
        with zipfile.ZipFile(io.BytesIO(blob)) as z:
            files.update({n: z.read(n) for n in z.namelist()})
    # One platform on page 2; the first page also has an older copy.
    listing = [dict(mock.artifacts[ids["linux-arm64"]], id=1)] + [{"name": "unrelated"}]*99 + list(mock.artifacts.values())
    runs = [queue]
    fault = None

    def actions(handler, rest, q):
        if fault == "500":
            return handler.js(500, {})
        if fault == "disconnect":
            handler.close_connection = True
            return
        if rest == ["runs", PUBLISH_RUN_ID]:
            return handler.js(200, {"id": int(PUBLISH_RUN_ID), "workflow_id": 42})
        if rest == ["runs", "700"]:
            return handler.js(200, queue)
        if rest == ["caches"]:
            key = q["key"][0]
            if q == {"ref": [ref], "key": [key], "per_page": ["100"]}:
                items = [dict(key=k, ref=ref) for keys in caches.values() for k in keys if k.startswith(key)]
                return handler.js(200, dict(total_count=len(items), actions_caches=items))
        if rest == ["workflows", "42", "runs"] and q == dict(head_sha=[rev], event=["merge_group"], status=["success"], per_page=["10"]):
            return handler.js(200, dict(workflow_runs=runs))
        if rest == ["runs", "700", "artifacts"] and q.get("per_page") == ["100"]:
            start = (int(q.get("page", ["1"])[0]) - 1)*100
            return handler.js(200, dict(total_count=len(listing), artifacts=listing[start:start+100]))
        return handler.js(404, {})

    mock.actions = actions
    def discover(label, hit=False, off=False, missing=(), miss_caches=(), **extra):
        output = os.path.join(tmp, "result-" + label)
        env = publisher_env(GITHUB_EVENT_NAME="push", GITHUB_REF=ref, GITHUB_SHA=rev, GITHUB_RUN_ID=PUBLISH_RUN_ID,
                            GITHUB_OUTPUT=output, PION_MERGE_QUEUE="on", PION_TOOLCHAIN_PUBLISH=" OFF " if off else "",
                            PION_CACHE_PREFIXES="\n".join(prefixes))
        env.update(extra)
        start = len(mock.requests)
        r = py_run([PY, "-I", pub, "discover-reuse", "--api", mock.url + "/api", "--repo", "o/r"],
                   env=env, timeout=30)
        got = read_kv(output)
        want = {"reuse_run_id": "700" if hit else "",
                "reuse_miss_caches": ",".join(sorted(miss_caches)) if hit else ""}
        want.update({"reuse_art_" + p.replace("-", "_"): a if hit and not off and p not in missing else "" for p, a in ids.items()})
        calls = mock.requests[start:]
        check("tc.discover." + label, r.returncode == 0 and got == want and len(read_lines(output)) == 7 and
              all(m == "GET" and auth and (not off or "/artifacts" not in path) for m, path, auth in calls),
              (got, calls[-2:], r.stdout, r.stderr))
        return got

    # No queue run: skip all cache lookups. A hit queries only the preferred full prefixes.
    runs.clear()
    discover("direct_push")
    check("tc.discover.no_cache_on_miss", len(mock.requests) == 2 and "/workflows/42/runs?" in mock.requests[1][1], mock.requests)
    runs.append(queue)
    runs.extend([dict(queue, id=600), dict(queue, id=800, event="pull_request")])
    discover("complete", hit=True, PION_CACHE_PREFIXES=",".join(prefixes))
    queries = [urllib.parse.parse_qs(urllib.parse.urlparse(path).query)["key"][0]
               for _, path, _ in mock.requests if "/actions/caches?" in path]
    check("tc.discover.preferred_keys", queries == [p + "full-" for p in prefixes[:2]] + exact + [qbe, qbe_win, qbe_win_arm64] + san, queries)
    del runs[1:]
    listing[0]["expired"] = True  # the older copy must not rescue the missing-platform cases
    for plat, aid in ids.items():
        item = mock.artifacts[aid]
        item["name"] = "wrong"
        discover("missing_" + plat, hit=True, missing=(plat,))
        item["name"] = "toolchain-" + plat
    # Zero staged artifacts still reuses the queue run's E2E/parity when caches are warm.
    saved_listing = list(listing)
    listing[:] = [{"name": "unrelated"}]
    discover("missing_all", hit=True, missing=tuple(ids))
    listing[:] = saved_listing
    item["expired"] = True
    discover("expired", hit=True, missing=(plat,))
    discover("disabled", hit=True, off=True)
    item["expired"] = False
    digest = item.pop("digest")
    discover("missing_digest", hit=True, missing=(plat,))
    for i, invalid in enumerate((123, "sha256:" + "a"*63, "sha256:" + "A"*64)):
        item["digest"] = invalid
        discover("invalid_digest_" + str(i), hit=True, missing=(plat,))
    item["digest"] = digest
    for label, expiry, ok in (("soon", iso(time.time() + 299), False), ("bad_expiry", "invalid", False),
                              ("fresh", iso(time.time() + 3600), True)):
        item["expires_at"] = expiry
        discover(label, hit=True, missing=() if ok else (plat,))
    del item["expires_at"]
    # A complete set on the first pages must not override the hard listing limit.
    initial = len(listing)
    listing.extend([{"name": "unrelated"}] * (2000 - initial))
    discover("twenty_pages", hit=True)
    listing.append({"name": "unrelated"})
    start = len(mock.requests)
    discover("too_many_pages")
    check("tc.discover.bounded_listing", sum("/artifacts?" in path for _, path, _ in mock.requests[start:]) <= 20, mock.requests[-1])
    del listing[initial:]
    for field, wrong in (("id", 701), ("head_sha", "e"*40)):
        old = item["workflow_run"][field]
        item["workflow_run"][field] = wrong
        discover("artifact_" + field, hit=True, missing=(plat,))
        item["workflow_run"][field] = old
    groups = ("x64-e2e", "arm64-prep", "wasmi", "msys2-ucrt64", "msys2-clangarm64", "qbe-darwin-arm64", "qbe-windows-x86_64", "qbe-windows-arm64",
              "qbe-san-linux-x86_64", "qbe-san-linux-arm64")
    import ast as _ast
    with open(os.path.join(os.path.dirname(PUBLISHER), "ci-required.py"), encoding="utf-8") as _fh:
        req_tree = _ast.parse(_fh.read())
    req_groups = next(
        {k.value for k in node.value.keys}
        for node in req_tree.body
        if isinstance(node, _ast.Assign)
        and any(isinstance(t, _ast.Name) and t.id == "CACHE_GROUP_JOBS" for t in node.targets)
    )
    check("tc.cache_groups.ci_required_parity", req_groups == set(groups), (sorted(req_groups), sorted(groups)))
    for i, key in enumerate(prefixes):
        saved, caches[key] = caches[key], []
        discover("cold_" + str(i), hit=True, miss_caches=(groups[i],))
        caches[key] = ([key.replace("c"*64, "d"*64) + "1"*16] if key == qbe
                       else [key.replace("e"*64, "f"*64) + "1"*16] if key == qbe_win
                       else [key.replace("9"*64, "4"*64) + "1"*16] if key == qbe_win_arm64
                       else [key.replace("6"*64, "8"*64).replace("7"*64, "8"*64) + "1"*16] if key in san
                       else [key + "part-" + "0"*16] if key not in exact
                       else [key + "-other"])
        discover("partial_" + str(i), hit=True, off=True, miss_caches=(groups[i],))
        caches[key] = saved
    saved_all = dict(caches)
    for key in prefixes:
        caches[key] = []
    discover("all_cold", hit=True, miss_caches=groups)
    caches.update(saved_all)
    discover("empty_hash", PION_CACHE_PREFIXES=",".join(prefixes).replace("a"*64, ""))
    # The MSYS2 and QBE keys are required too (a main push must run the bootstraps that save them).
    discover("no_msys2", PION_CACHE_PREFIXES=",".join(prefixes[:3] + [qbe, qbe_win, qbe_win_arm64] + san))
    discover("no_qbe", PION_CACHE_PREFIXES=",".join(prefixes[:5] + [qbe_win, qbe_win_arm64] + san))
    discover("no_qbe_win", PION_CACHE_PREFIXES=",".join(prefixes[:6] + [qbe_win_arm64] + san))
    discover("no_qbe_win_arm64", PION_CACHE_PREFIXES=",".join(prefixes[:7] + san))
    discover("no_qbe_san", PION_CACHE_PREFIXES=",".join(prefixes[:8]))
    discover("no_qbe_san_arm64", PION_CACHE_PREFIXES=",".join(prefixes[:9]))
    discover("dup_qbe_san", PION_CACHE_PREFIXES=",".join(prefixes[:9] + [san[0]]))
    discover("dup_msys2", PION_CACHE_PREFIXES=",".join(prefixes[:4] + ["msys2-ucrt64-v2-gcc", qbe, qbe_win, qbe_win_arm64] + san))
    discover("queue_off", PION_MERGE_QUEUE="off")
    discover("other_branch", GITHUB_REF="refs/heads/dev")
    discover("pr", GITHUB_EVENT_NAME="pull_request")
    discover("bad_sha", GITHUB_SHA="head")
    discover("bad_id", GITHUB_RUN_ID="0")
    discover("no_token", GH_TOKEN="")
    for fault in ("500", "disconnect"):
        discover(fault)
    fault = None

    # The outputs are a single record even when discovery misses.
    from unittest.mock import Mock, mock_open
    ct = load_module(PUBLISHER, "ci_toolchain_reuse")
    ct.os = Mock(environ={"GITHUB_OUTPUT": "outputs"})
    ct.open = mock_open()
    ct.log = Mock()
    ct.discover_reuse = Mock(side_effect=ct.Fail("miss"))
    ct.cmd_discover_reuse(None)
    writes = ct.open.return_value.write.call_args_list
    check("tc.discover.single_write", len(writes) == 1 and len(writes[0][0][0].splitlines()) == 7, writes)
    # Pin the threshold without racing the wall clock.
    ct.time = Mock()
    ct.time.time.return_value = 1000000000
    check("tc.discover.expiry_boundary", ct.usable_artifact(dict(item, expires_at=iso(1000000300)))
          and not ct.usable_artifact(dict(item, expires_at=iso(1000000299))), item["name"])

    def refuse(label, source="700"):
        start = len(mock.requests)
        r, children = run_publish(tmp, pub, mock, rev, artifacts=ids, extra_env={"PION_TOOLCHAIN_SOURCE_RUN_ID": source})
        check("tc.queue.refuse." + label, r.returncode == 1 and not children and not mock.releases
              and all(m == "GET" and "/actions/runs/" in path for m, path, _ in mock.requests[start:]),
              (r.stdout, r.stderr, children, mock.requests[start:]))
    for field, wrong in (("event", "pull_request"), ("head_sha", "e"*40), ("conclusion", "failure"),
                         ("status", "in_progress"), ("workflow_id", 41), ("head_branch", "gh-readonly-queue/dev/pr-1"),
                         ("id", 699)):
        old, queue[field] = queue[field], wrong
        discover("wrong_" + field)
        refuse(field)
        queue[field] = old
    for source in ("not-numeric", "0700", "700 ", "9"*20):
        refuse(source, source)
    queue["head_branch"] = None
    discover("null_branch", hit=True)
    queue["head_branch"] = branch
    outputs = discover("publish", hit=True)
    arts = {p: outputs.get("reuse_art_" + p.replace("-", "_"), "") for p in TARGETS}
    # Mixed-source publish: 4 platforms from verified merge_group run 700, 1 re-staged in this main push run.
    rerun_plat = "windows-arm64"
    rerun_name = f"pion-{rev}-{rerun_plat}.zip"
    rerun_pkg = commit_pkg(rev, rerun_plat, tag="rerun")
    rerun_blob = zip_of([(rerun_name, rerun_pkg), (rerun_name + ".sha256", sha_line(rerun_pkg, rerun_name))])
    rerun_art = mock.add_artifact("toolchain-" + rerun_plat, rerun_blob, run_id=PUBLISH_RUN_ID, head_sha=rev)
    rogue_art = mock.add_artifact("toolchain-" + rerun_plat, rerun_blob, run_id="701", head_sha=rev)
    rogue_arts = dict(arts, **{rerun_plat: rogue_art})
    r_rogue, children_rogue = run_publish(tmp, pub, mock, rev, artifacts=rogue_arts, extra_env={"PION_TOOLCHAIN_SOURCE_RUN_ID": "700"})
    check("tc.queue.refuse_third_run", r_rogue.returncode == 1 and children_rogue == []
          and mock.blob(rerun_name) is None and mock.blob(f"pion-{rev}-linux-x86_64.tar.gz") == files[f"pion-{rev}-linux-x86_64.tar.gz"],
          (r_rogue.stdout, r_rogue.stderr, children_rogue))
    mixed_arts = dict(arts, **{rerun_plat: rerun_art})
    r, children = run_publish(tmp, pub, mock, rev, artifacts=mixed_arts, extra_env={"PION_TOOLCHAIN_SOURCE_RUN_ID": outputs.get("reuse_run_id", "")})
    want_files = dict(files)
    want_files[rerun_name] = rerun_pkg
    want_files[rerun_name + ".sha256"] = sha_line(rerun_pkg, rerun_name)
    check("tc.queue.publish_mixed", r.returncode == 0 and children == [] and len(want_files) == 10
          and all(mock.blob(n) == b for n, b in want_files.items()), (r.stdout, r.stderr, children))

    # Parallel publish: 4 valid platforms must reach the upload barrier concurrently (a serial
    # loop deadlocks it), while 1 failing platform stays isolated and logs stay sorted.
    rev_p = "9f" * 20
    pub_p, _ = pub_repo(tmp, rev_p)
    fail_plat = "windows-x86_64"
    ok_plats = [p for p in TARGETS if p != fail_plat]
    p_arts, p_files = {}, {}
    for plat in TARGETS:
        name = f"pion-{rev_p}-{plat}" + (".zip" if plat.startswith("windows-") else ".tar.gz")
        pkg = commit_pkg(rev_p, plat)
        blob = zip_of([(name, pkg), (name + ".sha256", sha_line(pkg, name))])
        aid = mock.add_artifact("toolchain-" + plat, blob, run_id=PUBLISH_RUN_ID, head_sha=rev_p)
        if plat == fail_plat:
            mock.artifacts[aid]["expired"] = True
        else:
            p_files[name] = pkg
            p_files[name + ".sha256"] = sha_line(pkg, name)
        p_arts[plat] = aid
    ok_archives = {f"pion-{rev_p}-{p}" + (".zip" if p.startswith("windows-") else ".tar.gz") for p in ok_plats}
    barrier = threading.Barrier(len(ok_plats), timeout=10)
    barrier_ok = []

    def upload_barrier(name):
        if name not in ok_archives:
            return True
        try:
            barrier.wait()
            barrier_ok.append(name)
            return True
        except threading.BrokenBarrierError:
            return False

    p_sum = os.path.join(tmp, "parallel-summary.md")
    req_start = len(mock.requests)
    mock.upload_hook = upload_barrier
    try:
        r_p, children_p = run_publish(tmp, pub_p, mock, rev_p, artifacts=p_arts,
                                      extra_env={"GITHUB_STEP_SUMMARY": p_sum})
    finally:
        mock.upload_hook = None
    p_reqs = mock.requests[req_start:]
    rel_creates = [x for x in p_reqs if x[0] == "POST" and x[1] == "/api/repos/o/r/releases"]
    asset_lists = [x for x in p_reqs if x[0] == "GET" and "/releases/" in x[1] and "/assets?" in x[1]]
    out_lines = r_p.stdout.splitlines()
    up_lines = [ln for ln in out_lines if ln.startswith(f"uploaded pion-{rev_p}-") and ".sha256" not in ln]
    ver_lines = [ln for ln in out_lines if ln.startswith(f"verified pion-{rev_p}-")]
    done_lines = [ln for ln in out_lines if ln.startswith("publish done in ")]
    summ_p = open(p_sum, encoding="utf-8").read() if os.path.exists(p_sum) else ""
    check("tc.publish.parallel_barrier_and_isolation",
          r_p.returncode == 1 and children_p == [] and len(barrier_ok) == len(ok_plats)
          and all(mock.blob(n) == b for n, b in p_files.items())
          and mock.blob(f"pion-{rev_p}-{fail_plat}.zip") is None,
          (barrier_ok, r_p.returncode, children_p, r_p.stdout[-800:], r_p.stderr[-400:]))
    check("tc.publish.parallel_shared_release_api",
          len(rel_creates) == 1 and len(asset_lists) == 2,
          (rel_creates, asset_lists))
    want_order = sorted(ok_plats)
    check("tc.publish.parallel_deterministic_output",
          len(up_lines) == len(want_order) and len(ver_lines) == len(want_order) and len(done_lines) == len(want_order)
          and all(want_order[i] in up_lines[i] for i in range(len(want_order)))
          and all(want_order[i] in ver_lines[i] for i in range(len(want_order)))
          and all(want_order[i] in done_lines[i] for i in range(len(want_order)))
          and all(f"| {p} | yes | yes | yes |  |" in summ_p for p in ok_plats)
          and f"| {fail_plat} | yes | yes | no | failed:" in summ_p,
          (up_lines, ver_lines, done_lines, summ_p))


def alive_identity_tests(tmp):
    """Self-tests for read_pid_file() and alive()/gone_within() process identity checks."""
    d = os.path.join(tmp, "alive-id")
    os.makedirs(d, exist_ok=True)
    p_only = os.path.join(d, "pid_only.pid")
    p_both = os.path.join(d, "pid_ctime.pid")
    p_empty = os.path.join(d, "empty.pid")
    write(p_only, b"12345")
    write(p_both, b"12345 9876543210")
    write(p_empty, b"")
    check("tc.alive_id.read_pid_only", read_pid_file(p_only) == (12345, None), read_pid_file(p_only))
    check("tc.alive_id.read_pid_ctime", read_pid_file(p_both) == (12345, 9876543210), read_pid_file(p_both))
    check("tc.alive_id.read_missing", read_pid_file(os.path.join(d, "missing.pid")) is None, "expected None")
    check("tc.alive_id.read_empty", read_pid_file(p_empty) is None, read_pid_file(p_empty))
    self_ct = win_handle_ctime(None) if WIN else None
    check("tc.alive_id.self_alive", alive(os.getpid(), self_ct), (os.getpid(), self_ct))
    if WIN:
        check("tc.alive_id.win_ctime_valid", self_ct is not None and self_ct > 0, self_ct)
        check("tc.alive_id.win_reused_pid_not_alive", self_ct is not None and not alive(os.getpid(), self_ct + 1), (os.getpid(), self_ct))
    p = subprocess.Popen([PY, "-c", "pass"])
    ct = win_handle_ctime(int(p._handle)) if WIN else None
    p.wait()
    check("tc.alive_id.exited_child_gone", gone_within((p.pid, ct), 5.0), (p.pid, ct))


def toolchain_tests(tmp):
    """The groups wait on timeouts most of the time: they run side by side, each against its own
    mock servers, so the section costs about its longest group. WIN_SUBSET (PION_SETUP_TEST_ONLY=
    toolchain-windows): only what needs a real Windows host (a real .exe stand-in fetched,
    checked, unpacked, self-tested and moved into place; a wrong-platform package refused; hung
    self-tests and a hung publisher build killed with their job objects); the pure logic runs
    in the Linux lint step."""
    # Nothing in the groups below may run git (the Windows job has none on PATH): a `git` that
    # fails and leaves calls.log goes first on every child's PATH; at the end it must never have
    # run. Set GIT_SPY before starting the parallel pool; the pre-check unit functions do not use
    # spy_path() (gate_tests invokes real git directly).
    spy_root = os.path.join(tmp, "git-spy")
    write_fake_pionc(os.path.join(spy_root, "bin", "git" + EXE), mode="spy")
    GIT_SPY["bin"] = os.path.join(spy_root, "bin")
    found = shutil.which("git", path=spy_path())
    check("tc.git_spy_first_on_path", found and os.path.normcase(os.path.dirname(os.path.abspath(found))) == os.path.normcase(GIT_SPY["bin"]), found)
    mocks = []

    def unit(fn):
        def u():
            fn(tempfile.mkdtemp(dir=tmp, prefix=fn.__name__ + "-"))
        u.__name__ = "tc." + fn.__name__
        return u

    def group(fn):
        def g():
            mock = MockGitHub()
            with CHECK_LOCK:
                mocks.append(mock)
            t0 = time.time()
            fn(tempfile.mkdtemp(dir=tmp, prefix=fn.__name__ + "-"), mock)
            with CHECK_LOCK:
                GROUP_TIMES.append(f"{fn.__name__} {time.time() - t0:.1f}s")
        g.__name__ = "tc." + fn.__name__
        return g

    # A failure (or crash) in one group never stops or hides the others: parallel() records it.
    pre_fns = (head_rev_tests, remove_tree_tests, alive_identity_tests, guard_tests) if WIN_SUBSET else (
        archive_unit_tests, gate_tests, head_rev_tests, remove_tree_tests, alive_identity_tests, guard_tests)
    groups = (publisher_run_tests, fetch_tests) if WIN_SUBSET else (publisher_tests, publisher_run_tests, fetch_tests, status_tests, reuse_tests)
    parallel(*(unit(fn) for fn in pre_fns), *(group(fn) for fn in groups))
    if os.environ.get("SETUP_PION_TEST_INJECT") == "group":  # reverse check: must turn the run red
        parallel(lambda: check("tc.injected", False, "injected failure in a worker"))
    spy_log = os.path.join(spy_root, "calls.log")
    check("tc.git_never_run", not os.path.exists(spy_log), read_lines(spy_log)[:3])
    headers = [h for m in mocks for h in m.storage.headers]
    check("tc.token_never_crossed_origins", headers and all("Authorization" not in h for h in headers), headers[:3])
    for m in mocks:
        m.close()


GROUP_TIMES = []


def archive_unit_tests(tmp):
    """In-process checks of the unpacker and version parsing (all hosts, Windows included)."""
    m = load_setup_module()
    d = tempfile.mkdtemp(dir=tmp, prefix="unpack-")
    # Padding the name with spaces still parses as the right line: only the size limit refuses it.
    line = b"0" * 64 + b"  a.tar.gz"
    padded = line + b" " * m.TOOLCHAIN_SHA_MAX + b"\n"
    check("tc.pair.sidecar_limit", m.toolchain_pair_problem("a.tar.gz", line + b"\n")[0] == ""
          and m.parse_sha_line(padded, "a.tar.gz") and m.toolchain_pair_problem("a.tar.gz", padded)[0] == "malformed",
          m.toolchain_pair_problem("a.tar.gz", padded))

    def try_unpack(label, data, zip_=False):
        path = os.path.join(d, label + (".zip" if zip_ else ".tar.gz"))
        with open(path, "wb") as f:
            f.write(data)
        out = os.path.join(d, label + "-out")
        os.makedirs(out)
        try:
            top = m.unpack_toolchain(path, out)
            return "ok", top
        except m.ToolchainMiss as e:
            return "miss", e.reason
        except (OSError, zipfile.BadZipFile, tarfile.TarError, EOFError) as e:  # fetch turns these into a miss too
            return "error", repr(e)

    def zip_of(entries):
        buf = io.BytesIO()
        with zipfile.ZipFile(buf, "w") as zf:
            for name, data in entries:
                zi = zipfile.ZipInfo(name)
                zi.external_attr = (stat.S_IFREG | 0o755) << 16
                zf.writestr(zi, data)
        return buf.getvalue()

    # A realistic Windows package: .exe names, zip; unpacks and has the files fetch requires.
    win = zip_of([("pion-0.1.0-gx-windows-arm64/bin/pionc.exe", b"MZ"), ("pion-0.1.0-gx-windows-arm64/bin/qbe.exe", b"MZ"),
                  ("pion-0.1.0-gx-windows-arm64/lib/libpionrt.a", b"!<arch>\n"),
                  ("pion-0.1.0-gx-windows-arm64/lib/libpionrt_simd.a", b"!<arch>\n")])
    r, top = try_unpack("win", win, True)
    check("tc.unpack.windows_zip", r == "ok" and m.missing_files(top, "windows-arm64") == [] and m.missing_files(top, "linux-arm64") == ["bin/pionc", "bin/qbe"],
          (r, top))
    bad = {
        "traversal": toolchain_tarball("pion-x", extra=[("pion-x/../../evil", b"x", 0o644, tarfile.REGTYPE)]),
        "symlink": toolchain_tarball("pion-x", extra=[("pion-x/bin/ln", b"", 0o777, tarfile.SYMTYPE)]),
        "two_tops": toolchain_tarball("pion-x", extra=[("other/file", b"x", 0o644, tarfile.REGTYPE)]),
        "duplicate": toolchain_tarball("pion-x", extra=[("pion-x/bin/qbe", b"again", 0o755, tarfile.REGTYPE)]),
        "case_collision": toolchain_tarball("pion-x", extra=[("pion-x/BIN/QBE", b"x", 0o755, tarfile.REGTYPE)]),
        "case_collision_dirs": toolchain_tarball("pion-x", extra=[("pion-x/Sub/a", b"x", 0o644, tarfile.REGTYPE), ("pion-x/sub/b", b"x", 0o644, tarfile.REGTYPE)]),
        "reserved_name": toolchain_tarball("pion-x", extra=[("pion-x/share/aux.txt", b"x", 0o644, tarfile.REGTYPE)]),
        "trailing_dot": toolchain_tarball("pion-x", extra=[("pion-x/share/x.", b"x", 0o644, tarfile.REGTYPE)]),
        "trailing_space": toolchain_tarball("pion-x", extra=[("pion-x/share/x ", b"x", 0o644, tarfile.REGTYPE)]),
        "colon": toolchain_tarball("pion-x", extra=[("pion-x/share/a:b", b"x", 0o644, tarfile.REGTYPE)]),
    }
    for label, data in bad.items():
        r, why = try_unpack(label, data)
        check(f"tc.unpack.rejects_{label}", r == "miss", (r, why))
    check("tc.unpack.nothing_escaped", not os.path.exists(os.path.join(tmp, "evil")), os.listdir(tmp))
    old_max = m.TOOLCHAIN_MAX_MEMBERS
    m.TOOLCHAIN_MAX_MEMBERS = 4
    r, why = try_unpack("too_many", toolchain_tarball("pion-x", extra=[(f"pion-x/f{i}", b"", 0o644, tarfile.REGTYPE) for i in range(5)]))
    check("tc.unpack.entry_limit", r == "miss" and "more than 4 entries" in why, (r, why))
    # A zip's count comes from its end record, before zipfile indexes the archive.
    r, why = try_unpack("too_many_zip", zip_of([(f"pion-x/f{i}", b"") for i in range(5)]), True)
    check("tc.unpack.entry_limit_zip", r == "miss" and "more than 4 entries" in why, (r, why))
    m.TOOLCHAIN_MAX_MEMBERS = old_max
    old_max = m.TOOLCHAIN_MAX_UNPACKED
    m.TOOLCHAIN_MAX_UNPACKED = 1000
    # Counted by what is written: a 5000-byte member against a 1000-byte budget (tar and zip).
    r, why = try_unpack("bytes_limit", toolchain_tarball("pion-x", extra=[("pion-x/big", b"y" * 5000, 0o644, tarfile.REGTYPE)]))
    check("tc.unpack.bytes_limit", r == "miss" and "more than 1 GiB" in why, (r, why))
    r, why = try_unpack("bytes_limit_zip", zip_of([("pion-x/big", b"y" * 5000)]), True)
    check("tc.unpack.bytes_limit_zip", r == "miss" and "more than 1 GiB" in why, (r, why))
    # A zip whose headers claim 10 bytes for a 5000-byte stored member: refused (CRC), never 5000 B written.
    lying = bytearray(zip_of([("pion-x/big", b"y" * 5000)]))
    for sig, offs in ((b"PK\x03\x04", (18, 22)), (b"PK\x01\x02", (20, 24))):
        at = lying.find(sig)
        for o in offs:
            lying[at + o:at + o + 4] = (10).to_bytes(4, "little")
    r, why = try_unpack("lying_sizes", bytes(lying), True)
    big = os.path.join(d, "lying_sizes-out", "pion-x", "big")
    check("tc.unpack.lying_zip_sizes", r != "ok" and (not os.path.exists(big) or os.path.getsize(big) <= 10), (r, why))
    m.TOOLCHAIN_MAX_UNPACKED = old_max
    check("tc.version.json_last_line", m.parse_version('note\n{"version":"0.1.0","target":"x"}\n') == {"version": "0.1.0", "target": "x"}
          and m.parse_version('"version" but no JSON') == {} and m.parse_version('{"version": 1}') == {}, "parse_version")
    check("tc.targets_table", m.TOOLCHAIN_TARGETS == TARGETS and set(m.TOOLCHAIN_TARGETS) == set(m.TOOLCHAIN_PLATFORMS), m.TOOLCHAIN_TARGETS)
    # The directory names scripts/package-release.sh gives: commit packages carry g<sha12>.
    r12 = "ab" * 20
    check("tc.top_names", m.toolchain_top_version(f"pion-0.1.0-g{r12[:12]}-linux-x86_64", r12, "linux-x86_64") == f"0.1.0-g{r12[:12]}"
          and not m.toolchain_top_version(f"pion-0.1.0-g{r12[:12]}-linux-arm64", r12, "linux-x86_64")
          and not m.toolchain_top_version("pion-0.1.0-gcdcdcdcdcdcd-linux-x86_64", r12, "linux-x86_64")
          and not m.toolchain_top_version("pion-0.1.0-linux-x86_64", r12, "linux-x86_64")
          and not m.toolchain_top_version(f"pion-0.1.0-g{r12[:12]}-linux-x86_64-extra", r12, "linux-x86_64"), "toolchain_top_version")
    # Only full commit SHAs: a tag (even one whose package directory would look like a commit's)
    # or a branch name has no asset.
    for bad_rev in ("v0.1.0", "v0.1.0-g47e63e6e579a", "main", r12[:12]):
        try:
            m.toolchain_asset(bad_rev, "linux-x86_64")
            refused = False
        except m.ToolchainMiss as e:
            refused = "not a full 40-hex commit SHA" in e.reason
        check(f"tc.asset.refuses.{bad_rev}", refused, bad_rev)
    # The download URL policy (fetch, status and the publisher's public reads).
    check("tc.url_policy", m.url_problem("https://github.com/x") == "" and m.url_problem("http://127.0.0.1:9/x") == ""
          and m.url_problem("http://[::1]:9/x") == "" and "HTTPS only" in m.url_problem("http://github.com/x")
          and "HTTPS only" in m.url_problem("http://198.51.100.1/x") and "HTTPS only" in m.url_problem("ftp://github.com/x"), "url_problem")
    # Identity: directory, manifest (required, bounded) and version must agree.
    top = os.path.join(d, f"pion-0.1.0-g{r12[:12]}-linux-x86_64")
    os.makedirs(top, exist_ok=True)

    def ident(raw):
        with open(os.path.join(top, "pion-package.json"), "wb") as f:
            f.write(raw)
        return m.toolchain_identity(top, r12, "linux-x86_64")

    good_m = json.dumps({"commit": r12, "platform": "linux-x86_64", "version": f"0.1.0-g{r12[:12]}"}).encode()
    check("tc.identity.ok", ident(good_m) == ("", "0.1.0"), ident(good_m))
    check("tc.identity.manifest_4096_ok", ident(good_m + b" " * (4096 - len(good_m)))[0] == "", "4096 bytes")
    check("tc.identity.manifest_oversize", "over 4096 bytes" in ident(good_m + b" " * (4097 - len(good_m)))[0], "4097 bytes")
    check("tc.identity.manifest_oversize_garbage", "over 4096 bytes" in ident(good_m + b" " * (4096 - len(good_m)) + b"garbage")[0], "tail")
    bad_v = json.dumps({"commit": r12, "platform": "linux-x86_64", "version": f"0.2.0-g{r12[:12]}"}).encode()
    check("tc.identity.manifest_version", "version '0.2.0-g" in ident(bad_v)[0], ident(bad_v))
    # The one pair rule both sides use.
    an_ = f"pion-{r12}-linux-x86_64.tar.gz"
    dg = "0" * 64
    check("tc.pair_rule", m.toolchain_pair_problem(an_, f"{dg}  {an_}\n".encode(), dg) == ("", "")
          and m.toolchain_pair_problem(an_, f"{dg}  {an_}\n".encode(), "1" * 64)[0] == "mismatch"
          and m.toolchain_pair_problem(an_, f"{dg}  other.tar.gz\n".encode(), dg)[0] == "malformed"
          and m.toolchain_pair_problem(an_, b"x", None)[0] == "malformed", "toolchain_pair_problem")
    shutil.rmtree(d, ignore_errors=True)


def publisher_tests(tmp, mock):
    rev = "ab" * 20
    good = toolchain_tarball("pion-0.1.0-gabababababab-linux-x86_64")
    other = toolchain_tarball("pion-0.1.0-gabababababab-linux-x86_64", extra=[("pion-0.1.0-gabababababab-linux-x86_64/README.md", b"rebuilt", 0o644, tarfile.REGTYPE)])
    name = f"pion-{rev}-linux-x86_64.tar.gz"

    # P1. First publish: only its shard's prerelease (never `Latest`), archive first, then its checksum.
    p1, _ = publish(tmp, mock, rev, ("Linux", "X64"), good)
    check("tc.publish.rc", p1.returncode == 0, p1.stdout + p1.stderr)
    # It executes only what it built itself: the bootstrapped pionc, the pionc_release that built,
    # package-release.sh, and (the executing check, before the upload) the compiler of the package
    # it just made, unpacked in its own pion-ci-identity- directory; never anything read back.
    def own_only(children, own):
        return all(c in own or c == "sh" or (os.sep + "pion-ci-identity-" in c and c.endswith(os.sep + "pionc")) for c in children)
    check("tc.stage.executes_own_build_only", p1.stage_children and own_only(p1.stage_children, p1.own)
          and any("pion-ci-identity-" in c for c in p1.stage_children), p1.stage_children)
    # The process holding the write token starts no process at all.
    check("tc.publish.executes_nothing", p1.pub is not None and p1.children == [], p1.children)
    rel = mock.releases.get("ci-toolchains-a")
    check("tc.publish.release", rel and rel["prerelease"] is True and rel["make_latest"] == "false" and rel["draft"] is False and rel["target_commitish"] == rev, rel and mock.public(rel))
    check("tc.publish.only_its_shard", sorted(mock.releases) == ["ci-toolchains-a"], sorted(mock.releases))
    g1 = relabel(good, rev)
    check("tc.publish.assets", mock.blob(name) == g1 and mock.blob(name + ".sha256") == sha_line(g1, name), sorted(rel["assets"]) if rel else None)
    posts = [p for m_, p, _ in mock.requests if m_ == "POST" and p.startswith("/upload/")]
    check("tc.publish.archive_before_checksum", len(posts) == 2 and name + ".sha256" not in posts[0] and posts[1].endswith(".sha256"), posts)

    # P2. Within the window, a rerun that built other bytes never replaces what was published; the
    # published checksum is read anonymously (through the cross-origin redirect) and verified.
    p2, _ = publish(tmp, mock, rev, ("Linux", "X64"), other)
    check("tc.republish.rc", p2.returncode == 0, p2.stdout + p2.stderr)
    check("tc.republish.first_write_wins", mock.blob(name) == g1 and mock.blob(name + ".sha256") == sha_line(g1, name), p2.stdout)
    check("tc.republish.verified", "as setup-pion's fetch checks them" in p2.stdout and "publish done" in p2.stdout, p2.stdout)
    check("tc.republish.executes_nothing", p2.children == [], p2.children)

    # P3. Archive published, checksum lost (a cut-off run): the rerun publishes the checksum of the
    # archive as published (its digest, or an anonymous download of it), not of its own rebuild.
    for with_digest in (True, False):
        rev2 = ("cd" if with_digest else "ce") * 20
        n2 = f"pion-{rev2}-linux-x86_64.tar.gz"
        g2 = relabel(good, rev2)
        mock.add_asset(mock.rel(rev2), n2, g2, digest=with_digest)
        n_store = len(mock.storage.headers)
        p3, _ = publish(tmp, mock, rev2, ("Linux", "X64"), other)
        tag = "digest" if with_digest else "download"
        check(f"tc.repair_checksum.{tag}.rc", p3.returncode == 0, p3.stdout + p3.stderr)
        check(f"tc.repair_checksum.{tag}.executes_nothing", p3.children == [], p3.children)
        check(f"tc.repair_checksum.{tag}.matches_published", mock.blob(n2) == g2 and mock.blob(n2 + ".sha256") == sha_line(g2, n2), mock.blob(n2 + ".sha256"))
        if not with_digest:
            check("tc.repair_checksum.download.anonymous_via_redirect", len(mock.storage.headers) > n_store
                  and all("Authorization" not in h for h in mock.storage.headers[n_store:]), mock.storage.headers[n_store:])

    # P4. Not `uploaded` and fresh: another run's upload in progress, left alone; stale: redone.
    rev3 = "cf" * 20
    n3 = f"pion-{rev3}-linux-x86_64.tar.gz"
    mock.add_asset(mock.rel(rev3), n3, b"partial", state="starter", created=time.time() - 30)
    p4, _ = publish(tmp, mock, rev3, ("Linux", "X64"), good)
    check("tc.in_progress_left_alone", p4.returncode == 0 and "being uploaded by another run" in p4.stdout
          and mock.asset(n3)["state"] == "starter" and n3 not in mock.deleted, p4.stdout + p4.stderr)
    mock.asset(n3)["created_at"] = iso(time.time() - 3600)
    p4b, _ = publish(tmp, mock, rev3, ("Linux", "X64"), good)
    check("tc.stale_upload_redone", p4b.returncode == 0 and mock.asset(n3)["state"] == "uploaded" and mock.blob(n3) == relabel(good, rev3)
          and "stale incomplete upload" in p4b.stdout, p4b.stdout + p4b.stderr)

    # P5. A published checksum that contradicts the published archive is reported, not overwritten.
    rev4 = "d0" * 20
    n4 = f"pion-{rev4}-linux-x86_64.tar.gz"
    mock.add_asset(mock.rel(rev4), n4, good)
    mock.add_asset(mock.rel(rev4), n4 + ".sha256", sha_line(other, n4))
    p5, _ = publish(tmp, mock, rev4, ("Linux", "X64"), good)
    check("tc.conflicting_checksum_fails", p5.returncode == 1 and "toolchain publish failed" in p5.stdout and mock.blob(n4 + ".sha256") == sha_line(other, n4), p5.stdout)

    # P5b. Before "publish done", the pair must pass the fetch's own rule: a `.sha256` with the
    # right digest but another file name, or a `.sha256` upload refused with 422 while nothing is
    # there, is a failure (warning + exit 1), never reported as published.
    rev5 = "b5" * 20
    n5 = f"pion-{rev5}-linux-x86_64.tar.gz"
    mock.add_asset(mock.rel(rev5), n5, relabel(good, rev5))
    mock.add_asset(mock.rel(rev5), n5 + ".sha256", sha_line(relabel(good, rev5), "pion-other-linux-x86_64.tar.gz"))
    p5b, _ = publish(tmp, mock, rev5, ("Linux", "X64"), good)
    check("tc.publish.misnamed_checksum_fails", p5b.returncode == 1 and "would be refused by setup-pion's fetch (malformed)" in p5b.stdout
          and "publish done" not in p5b.stdout, p5b.stdout + p5b.stderr)
    rev6 = "b6" * 20
    n6 = f"pion-{rev6}-linux-x86_64.tar.gz"
    mock.upload_422.add(n6 + ".sha256")
    p5c, _ = publish(tmp, mock, rev6, ("Linux", "X64"), good)
    mock.upload_422.discard(n6 + ".sha256")
    check("tc.publish.checksum_422_without_asset_fails", p5c.returncode == 1 and f"{n6}.sha256 is not published as uploaded" in p5c.stdout
          and "publish done" not in p5c.stdout, p5c.stdout + p5c.stderr)

    # P5d. `run` uploads only a package the fetch would accept as this commit's for this platform:
    # it checks the package it just built with the fetch's own identity rule before any upload.
    # Each case its own commit, so one case's upload can never mask another's.
    for label, rev7, data in (("none", "b7" * 20, good), ("other_commit", "ba" * 20, relabel(good, "b8" * 20)),
                              ("other_platform", "bb" * 20, relabel(good, "bb" * 20, "linux-arm64")),
                              ("other_target", "bc" * 20, relabel(good, "bc" * 20, target="arm64"))):
        n_w = len(mock.writes(0))
        pm, _ = publish(tmp, mock, rev7, ("Linux", "X64"), data, label=False)
        check(f"tc.run.identity_{label}_refused", pm.returncode == 1 and "would be refused by setup-pion's fetch" in pm.stdout
              and "publish done" not in pm.stdout and len(mock.writes(0)) == n_w, pm.stdout + pm.stderr)
    # PION_TOOLCHAIN_READ_TIMEOUT_S can only shorten the 10 s wait; anything unusable is 10.
    ct_rt = load_module(PUBLISHER, "ci_toolchain_read_timeout")
    want_rt = {"": 10.0, "1": 1.0, "0.2": 1.0, "3.5": 3.5, "60": 10.0, "nan": 10.0, "NaN": 10.0, "inf": 10.0, "-inf": 10.0, "x": 10.0}
    got_rt = {}
    saved_rt = os.environ.get("PION_TOOLCHAIN_READ_TIMEOUT_S")
    try:
        for v in want_rt:
            os.environ["PION_TOOLCHAIN_READ_TIMEOUT_S"] = v
            got_rt[v] = ct_rt.read_timeout_s()
    finally:
        if saved_rt is None:
            os.environ.pop("PION_TOOLCHAIN_READ_TIMEOUT_S", None)
        else:
            os.environ["PION_TOOLCHAIN_READ_TIMEOUT_S"] = saved_rt
    check("tc.publish.read_timeout_env", got_rt == want_rt, got_rt)
    # until_reached itself: exhausting the cap is a failure, the deadlines it tries are capped.
    tried = []
    with CHECK_LOCK:
        n_fail = len(FAILS)
    got = until_reached("tc.until_reached_probe", lambda d: tried.append(d) or d, lambda r: False, 6)
    with CHECK_LOCK:
        probe = [f for f in FAILS[n_fail:] if f.startswith("tc.until_reached_probe.reached")]
        for f in probe:
            FAILS.remove(f)
    check("tc.until_reached_exhausted_fails", got == (None, 64) and tried == [6, 12, 24, 48, 64] and len(probe) == 1, (got, tried, probe))
    tried.clear()
    got = until_reached("tc.until_reached_probe_ok", lambda d: tried.append(d) or d, lambda r: r >= 8, 2)
    check("tc.until_reached_stops_when_reached", got == (8, 8) and tried == [2, 4, 8], (got, tried))

    # P5g / P5f / P5h / P5e are independent (distinct commits and shards, no shared mock flags).
    def p5g_hung_selftest():
        revh = "bf" * 20

        def hung_selftest(d):
            piddir = tempfile.mkdtemp(dir=tmp, prefix="hang-selftest-")
            t0 = time.time()
            ph, _ = publish(tmp, mock, revh, ("Linux", "X64"), relabel(good, revh, mode="hang"), label=False, extra_args=["--deadline-s", str(d)],
                            extra_env={"JOB_START_EPOCH": str(int(time.time())), "SETUP_PION_TEST_PIDDIR": piddir})
            pid_file = os.path.join(piddir, "hang.pid")
            return ph, time.time() - t0, read_pid_file(pid_file)

        res, dh = until_reached("tc.run.hung_selftest", hung_selftest, lambda r: r[2] is not None, 4)
        if res is not None:
            ph, dt, pid = res
            check("tc.run.watchdog_stops_hung_selftest", ph.returncode == 1 and "stopped by the watchdog" in ph.stdout and dt < dh + BACKSTOP_S,
                  (dh, round(dt, 1), pid, ph.stdout[-300:], ph.stderr[-300:]))
            check("tc.run.watchdog_killed_selftest_tree", gone_within(pid), f"self-test stand-in pid {pid} survived the watchdog")

    def p5f_oversized_checksum():
        rev9 = "be" * 20
        n9 = f"pion-{rev9}-linux-x86_64.tar.gz"
        mock.add_asset(mock.rel(rev9), n9, relabel(good, rev9))
        mock.add_asset(mock.rel(rev9), n9 + ".sha256", sha_line(relabel(good, rev9), n9)[:-1] + b" " * 5000 + b"\n")
        pz, _ = publish(tmp, mock, rev9, ("Linux", "X64"), good)
        check("tc.publish.oversized_checksum_fails", pz.returncode == 1 and "toolchain publish failed" in pz.stdout
              and (f"(> {4096})" in pz.stdout or f"exceeds {4096} bytes" in pz.stdout)
              and "publish done" not in pz.stdout, pz.stdout + pz.stderr)

    def p5h_missing_file(i, gone):
        def run_one():
            revm = ("%d7" % i) * 20  # shards 0-2: untouched by the pruning checks below
            nm = f"pion-{revm}-linux-x86_64.tar.gz"
            mock.add_asset(mock.rel(revm), nm, relabel(good, revm, skip=(gone,)))
            pm2, _ = publish(tmp, mock, revm, ("Linux", "X64"), good)
            check(f"tc.publish.published_missing_{gone.split('/')[-1]}_refused", pm2.returncode == 1 and f"missing {gone}" in pm2.stdout
                  and "publish done" not in pm2.stdout and mock.asset(nm + ".sha256") is None, pm2.stdout + pm2.stderr)
        run_one.__name__ = f"p5h_{gone.split('/')[-1]}"
        return run_one

    def p5e_published_identity():
        rev8 = "b9" * 20
        mock.add_asset(mock.rel(rev8), f"pion-{rev8}-linux-x86_64.tar.gz", good)
        pv, _ = publish(tmp, mock, rev8, ("Linux", "X64"), good)
        check("tc.publish.published_identity_checked", pv.returncode == 1 and "would be refused by setup-pion's fetch" in pv.stdout
              and "publish done" not in pv.stdout, pv.stdout + pv.stderr)

    def p5i_orphan_tag():
        mock.orphan_tags.add("ci-toolchains-8")
        n_r = len(mock.requests)
        po2, _ = publish(tmp, mock, "8a" * 20, ("Linux", "X64"), good)
        check("tc.publish.release_missing_tag_kept", po2.returncode == 1 and "release `ci-toolchains-8` is missing but its tag still exists" in po2.stdout
              and "not an upload failure" in po2.stdout and not any(p_.startswith("/upload/") and "8a" * 20 in p_ for m_, p_, _ in mock.writes(n_r)), po2.stdout + po2.stderr)

    def p6_p7_pruning():
        # P6. Pruning keeps each (shard, platform)'s newest commits only, `.sha256` before the archive;
        # other shards and platforms are untouched. Shard c holds x64 cd.., ce.., cf.. (oldest first).
        def shard_revs(tag, plat):
            names = mock.releases.get(tag, {}).get("assets", {})
            return sorted({n.split("-")[1] for n in names if n.endswith((f"{plat}.tar.gz", f"{plat}.tar.gz.sha256"))})

        arm_rev = "c2" * 20
        pa, _ = publish(tmp, mock, arm_rev, ("Linux", "ARM64"), good)
        check("tc.prune.arm_publish", pa.returncode == 0, pa.stdout + pa.stderr)
        newest_c = "c1" * 20
        n_del = len(mock.deleted)
        pp, _ = publish(tmp, mock, newest_c, ("Linux", "X64"), good, keep=2)
        check("tc.prune.rc", pp.returncode == 0 and "pruned 4 assets" in pp.stdout, pp.stdout + pp.stderr)
        check("tc.prune.keeps_newest_in_shard", shard_revs("ci-toolchains-c", "linux-x86_64") == sorted([rev3, newest_c]), shard_revs("ci-toolchains-c", "linux-x86_64"))
        gone = mock.deleted[n_del:]
        check("tc.prune.sha256_first", len(gone) == 4 and gone[0].endswith(".sha256") and not gone[1].endswith(".sha256")
              and gone[2].endswith(".sha256"), gone)
        check("tc.prune.other_platform_kept", shard_revs("ci-toolchains-c", "linux-arm64") == [arm_rev], shard_revs("ci-toolchains-c", "linux-arm64"))
        check("tc.prune.other_shards_kept", shard_revs("ci-toolchains-a", "linux-x86_64") == [rev] and shard_revs("ci-toolchains-d", "linux-x86_64") == [rev4],
              (shard_revs("ci-toolchains-a", "linux-x86_64"), shard_revs("ci-toolchains-d", "linux-x86_64")))

        # P7. The contract is "never replaced while it exists": a pruned commit whose CI is re-run is
        # published again (here with other bytes and their own checksum). The commit being published
        # is never pruned by its own run, even when another commit's first asset looks newer.
        old_c = "cd" * 20
        po, _ = publish(tmp, mock, old_c, ("Linux", "X64"), other, keep=3)
        o_c = relabel(other, old_c)
        check("tc.prune.republish_after_prune", po.returncode == 0 and mock.blob(f"pion-{old_c}-linux-x86_64.tar.gz") == o_c
              and mock.blob(f"pion-{old_c}-linux-x86_64.tar.gz.sha256") == sha_line(o_c, f"pion-{old_c}-linux-x86_64.tar.gz"), po.stdout + po.stderr)
        future = "c4" * 20
        mock.add_asset(mock.rel(future), f"pion-{future}-linux-x86_64.tar.gz", good, created=time.time() + 100)
        own = "c5" * 20
        pk, _ = publish(tmp, mock, own, ("Linux", "X64"), good, keep=1)
        check("tc.prune.own_rev_kept", pk.returncode == 0 and shard_revs("ci-toolchains-c", "linux-x86_64") == [own], (shard_revs("ci-toolchains-c", "linux-x86_64"), pk.stdout))
        newest = "f1" * 20
        pf, _ = publish(tmp, mock, newest, ("Linux", "X64"), good, keep=1)
        check("tc.prune.shard_f", pf.returncode == 0 and "pruned 0 assets" in pf.stdout and shard_revs("ci-toolchains-c", "linux-x86_64") == [own], pf.stdout)

    parallel(
        p5g_hung_selftest,
        p5f_oversized_checksum,
        *(p5h_missing_file(i, g) for i, g in enumerate(("bin/pionc", "bin/qbe", "lib/libpionrt.a", "lib/libpionrt_simd.a"))),
        p5i_orphan_tag,
        p5e_published_identity,
        p6_p7_pruning,
        width=4,
    )

    check("tc.token.only_api_requests", all(not auth for _, p, auth in mock.requests if p.startswith("/releases/download/")), "auth on download")

    # P11. The token only over HTTPS (plain HTTP only to loopback); a broken HTTP answer is a
    # clean failure with the warning, not a traceback.
    ct = load_module(PUBLISHER, "ci_toolchain")
    for url in ("http://api.example.invalid/x", "https://evil.example.invalid/x"):
        try:
            ct.GitHub("http://api.example.invalid" if url.startswith("http:") else "https://api.example.invalid", "o/r", "t").request("GET", url)
            refused = False
        except ct.Fail as e:
            refused = "refusing to send the token" in str(e)
        check(f"tc.token.refused.{url.split(':')[0]}", refused, url)
    try:
        ct.public_get("http://198.51.100.1/x", 5, 4096)
        refused = False
    except ct.Fail as e:
        refused = "HTTPS only" in str(e)
    check("tc.publisher.public_read_https_only", refused, "public_get over plain HTTP")
    # The publisher's anonymous reads are bounded like the fetch's (setup-pion-ci.py http_get).
    try:
        ct.public_get(mock.asset(f"pion-{rev}-linux-x86_64.tar.gz")["browser_download_url"], 10, 100)
        bounded, _why = False, "no error"
    except ct.Fail as e:
        bounded, _why = ("(> 100)" in str(e) or "exceeds 100 bytes" in str(e)), str(e)
    check("tc.publisher.public_read_bounded", bounded, "public_get read past max_bytes: " + _why)
    mock.api_garbage = True
    pg, _ = publish(tmp, mock, "c6" * 20, ("Linux", "X64"), good)
    mock.api_garbage = False
    check("tc.publish.bad_http_answer_is_clean", pg.returncode == 1 and "toolchain publish failed" in pg.stdout and "Traceback" not in pg.stderr,
          (pg.stdout[-300:], pg.stderr[-300:]))


def hung_build_test(tmp, _shared_mock, deadline_s=6):
    def hung_build():
        # Its own checkout: `stage` builds the checked-out HEAD.
        publisher, _ = pub_repo(os.path.join(tmp, "hb"))
        # A hung `--release` build: the watchdog kills its whole process tree (Windows: job object).
        def attempt(d):
            hang_dir = tempfile.mkdtemp(dir=tmp, prefix="hang-build-")
            os.makedirs(os.path.join(hang_dir, "bin"), exist_ok=True)
            hang_pionc = write_fake_pionc(os.path.join(hang_dir, "bin", "pionc" + EXE), mode="hang")
            for need in ("qbe", "libpionrt.a", "libpionrt_cli.a"):
                write(os.path.join(hang_dir, "out", need))
            t0 = time.time()
            hb = py_run([PY, publisher, "stage", "--pionc", hang_pionc, "--out-dir", os.path.join(hang_dir, "out"),
                         "--dist", os.path.join(hang_dir, "dist"), "--deadline-s", str(d)],
                        env=publisher_env(GITHUB_EVENT_NAME="push", GITHUB_REF="refs/heads/main", JOB_START_EPOCH=str(int(time.time()))),
                        timeout=d + 60)
            pid_file = os.path.join(hang_dir, "hang.pid")
            return hb, time.time() - t0, pid_file, read_pid_file(pid_file)

        res, dl = until_reached("tc.stage.hung_build", attempt, lambda r: r[3] is not None, deadline_s)
        if res is None:
            return
        hb, dt, pid_file, pid = res
        check("tc.stage.watchdog_stops_hung_build", hb.returncode == 1 and "stopped by the watchdog" in hb.stdout and dt < dl + BACKSTOP_S,
              (dl, round(dt, 1), hb.stdout[-400:], hb.stderr[-400:]))
        check("tc.stage.watchdog_build_started", pid is not None, (pid_file, hb.stdout[-300:]))
        check("tc.stage.watchdog_killed_tree", pid is None or gone_within(pid), f"build stand-in pid {pid} survived the watchdog")

    return hung_build


def publisher_run_tests(tmp, mock):
    """The two entry points: the gate, the token kept from children (and out of `stage`), what
    `publish` accepts from its --dist, the time budget."""
    good = toolchain_tarball("pion-0.1.0-gx-linux-x86_64")
    if WIN_SUBSET:
        return parallel(hung_build_test(tmp, mock, deadline_s=6))
    PUBLISHER, head = pub_repo(tmp)  # a checkout whose HEAD the tests know
    # P8. No child of `stage` sees a token (it needs none; a stray one is dropped at start-up).
    e = publisher_env(GITHUB_EVENT_NAME="push", GITHUB_REF="refs/heads/main", JOB_START_EPOCH=str(int(time.time())))
    probe = os.path.join(tmp, "env-probe")
    os.makedirs(probe, exist_ok=True)
    os.makedirs(os.path.join(probe, "bin"), exist_ok=True)
    fake_pionc = write_fake_pionc(os.path.join(probe, "bin", "pionc" + EXE), mode="envdump")
    for need in ("qbe", "libpionrt.a", "libpionrt_cli.a"):
        write(os.path.join(probe, "out", need))
    pe = py_run([PY, PUBLISHER, "stage", "--pionc", fake_pionc, "--out-dir", os.path.join(probe, "out"), "--dist", os.path.join(probe, "dist")],
                env=e, timeout=60)
    child = open(os.path.join(probe, "child-env.json")).read() if os.path.exists(os.path.join(probe, "child-env.json")) else ""
    check("tc.token.not_in_child_env", child and "test-token" not in child and "GH_TOKEN" not in child, (child[:200], pe.stdout[-500:]))
    check("tc.stage.build_failure_soft", pe.returncode == 1 and "pionc --release build: exit 1" in pe.stdout
          and not os.listdir(os.path.join(probe, "dist")) if os.path.isdir(os.path.join(probe, "dist")) else pe.returncode == 1, pe.stdout + pe.stderr)

    # P9. Neither stage nor publish from a PR, a different merge queue,
    # workflow_dispatch (even on main), another branch, PION_TOOLCHAIN_PUBLISH=off -> no build, no
    # API call at all; and no flag overrides it (`--force` is not an option of either).
    for cmd in ("stage", "publish"):
        rf = py_run([PY, PUBLISHER, cmd, "--force"] + (["--pionc", fake_pionc] if cmd == "stage" else []),
                    env=publisher_env(GITHUB_EVENT_NAME="pull_request", GITHUB_REF="refs/pull/1/merge"), timeout=30)
        check(f"tc.{cmd}.no_force_flag", rf.returncode == 2 and "unrecognized arguments: --force" in rf.stderr, rf.stdout + rf.stderr)
    for label, extra in (("pr", {"GITHUB_EVENT_NAME": "pull_request", "GITHUB_REF": "refs/pull/1/merge"}),
                         ("other_queue", {"GITHUB_EVENT_NAME": "merge_group", "GITHUB_REF": "refs/heads/gh-readonly-queue/dev/pr-1"}),
                         ("queue_off", {"GITHUB_EVENT_NAME": "merge_group", "GITHUB_REF": "refs/heads/gh-readonly-queue/main/pr-1",
                                        "PION_TOOLCHAIN_PUBLISH": "off"}),
                         ("dispatch", {"GITHUB_EVENT_NAME": "workflow_dispatch", "GITHUB_REF": "refs/heads/main"}),
                         ("no_event", {}),
                         ("branch", {"GITHUB_EVENT_NAME": "push", "GITHUB_REF": "refs/heads/dev"}),
                         ("off", {"GITHUB_EVENT_NAME": "push", "GITHUB_REF": "refs/heads/main", "PION_TOOLCHAIN_PUBLISH": "off"})):
        n0 = len(mock.requests)
        rs = py_run([PY, PUBLISHER, "stage", "--pionc", fake_pionc, "--out-dir", os.path.join(probe, "out"), "--dist", os.path.join(tmp, "gate-dist")],
                    env=publisher_env(JOB_START_EPOCH=str(int(time.time())), **extra), timeout=30)
        rp = py_run([PY, PUBLISHER, "publish", "--dist", os.path.join(tmp, "gate-dist"), "--repo", "o/r", "--api", mock.url + "/api"],
                    env=publisher_env(JOB_START_EPOCH=str(int(time.time())), GITHUB_SHA=head, **extra), timeout=30)
        check(f"tc.gate.{label}", rs.returncode == 0 and "not staging:" in rs.stdout and not os.path.exists(os.path.join(tmp, "gate-dist"))
              and rp.returncode == 0 and "not publishing:" in rp.stdout and len(mock.requests) == n0, (rs.stdout, rp.stdout, mock.requests[n0:]))

    # P9b. `stage` builds only the checked-out HEAD: --rev or GITHUB_SHA naming another commit fails
    # before anything is built or packaged (no archive), dry run or not.
    other = ("0" if head[0] != "0" else "1") * 40
    for label, args, extra in (("rev", ["--dry-run", "--rev", other], {}), ("github_sha", ["--dry-run"], {"GITHUB_SHA": other}),
                               ("push_rev", ["--rev", other], {"GITHUB_EVENT_NAME": "push", "GITHUB_REF": "refs/heads/main"})):
        dist = tempfile.mkdtemp(dir=tmp, prefix="dist-rev-")
        r = py_run([PY, PUBLISHER, "stage", *args, "--pionc", fake_pionc, "--out-dir", os.path.join(probe, "out"), "--dist", dist],
                   env=publisher_env(JOB_START_EPOCH=str(int(time.time())), **extra), timeout=60)
        check(f"tc.stage.head_only_{label}", r.returncode == 1 and f"{other} is not the checked-out commit {head}" in r.stdout
              and os.listdir(dist) == [], r.stdout + r.stderr)

    # P9c. `publish` takes each platform's package only by the artifact ID its bootstrap job
    # output, and only after checking the artifact (this run, this commit, its exact name, not
    # expired, the server's digest of the bytes downloaded) and reading the two expected entries
    # of its ZIP in memory. Every case: the other platform's good artifact is published, this one
    # is not; nothing outside the publisher's own temporary directory changes (the checkout's
    # scripts included); no process is started; the store never sees the token.
    def tree(root, skip):
        out = {}
        for dp, dns, fns in os.walk(root):
            dns[:] = [d for d in dns if os.path.join(dp, d) != skip]
            for n in fns:
                pth = os.path.join(dp, n)
                with open(pth, "rb") as f:
                    out[os.path.relpath(pth, root)] = hashlib.sha256(f.read()).hexdigest()
        return out

    case_no = [0x40]
    art_tasks = []

    def art_case(label, bad, want, expect_fail=True):
        """Queue an independent artifact-rejection case on a fresh commit."""
        case_no[0] += 1
        rev = ("%02x" % case_no[0]) * 20

        def run_art():
            work = tempfile.mkdtemp(dir=tmp, prefix=f"art-{label}-")
            publisher, _ = pub_repo(work, rev)
            tmpdir = os.path.join(work, "tmp")
            os.makedirs(tmpdir)
            good_arm = mock.add_artifact("toolchain-linux-arm64", zip_of([
                (f"pion-{rev}-linux-arm64.tar.gz", relabel(good, rev, "linux-arm64")),
                (f"pion-{rev}-linux-arm64.tar.gz.sha256", sha_line(relabel(good, rev, "linux-arm64"), f"pion-{rev}-linux-arm64.tar.gz"))]), head_sha=rev)
            arts = {"linux-arm64": good_arm}
            x86 = bad(rev, mock)
            if x86 is not None:
                arts["linux-x86_64"] = x86
            before = tree(work, tmpdir)
            n0 = len(mock.requests)
            r, children = run_publish(work, publisher, mock, rev, artifacts=arts, extra_env={"TMPDIR": tmpdir, "TEMP": tmpdir, "TMP": tmpdir,
                                                                                             "PYTHONDONTWRITEBYTECODE": "1",
                                                                                             "PION_TOOLCHAIN_READ_TIMEOUT_S": "1"})
            after = tree(work, tmpdir)
            x86_name, arm_name = f"pion-{rev}-linux-x86_64.tar.gz", f"pion-{rev}-linux-arm64.tar.gz"
            ok = (r.returncode == (1 if expect_fail else 0) and (want in r.stdout) and children == [] and after == before
                  and mock.asset(arm_name) is not None and mock.asset(x86_name) is None
                  and not any(p_.startswith("/upload/") and x86_name in p_ for m_, p_, _ in mock.writes(n0))
                  and not os.path.exists(os.path.join(tmp, "x")) and os.listdir(tmpdir) == []
                  and "SECRETSIG" not in r.stdout + r.stderr)
            check(f"tc.publish.artifact_{label}", ok, (r.returncode, children, sorted(set(after) ^ set(before)), os.listdir(tmpdir), r.stdout[-700:], r.stderr[-300:]))

        run_art.__name__ = f"art.{label}"
        art_tasks.append(run_art)

    def good_entries(rev, plat="linux-x86_64", data=None):
        data = data or relabel(good, rev, plat)
        n = f"pion-{rev}-{plat}.tar.gz"
        return [(n, data), (n + ".sha256", sha_line(data, n))]

    def entries_case(label, make, want):
        art_case(label, lambda rev, m: m.add_artifact("toolchain-linux-x86_64", zip_of(make(rev)), head_sha=rev), want)

    # The ZIP itself.
    entries_case("traversal", lambda rev: good_entries(rev) + [("a/../../x", b"x")], "declares 3 entries")
    entries_case("traversal_in_place", lambda rev: [("a/../../x", b"x"), good_entries(rev)[1]], "not exactly")
    entries_case("absolute_path", lambda rev: [("/" + good_entries(rev)[0][0], good_entries(rev)[0][1]), good_entries(rev)[1]], "not exactly")
    entries_case("backslash", lambda rev: [("sub\\" + good_entries(rev)[0][0], good_entries(rev)[0][1]), good_entries(rev)[1]], "not exactly")
    entries_case("symlink_entry", lambda rev: [(good_entries(rev)[0][0], b"/etc/passwd", stat.S_IFLNK | 0o777), good_entries(rev)[1]],
                 "is not a regular file")
    entries_case("duplicate_entry", lambda rev: good_entries(rev) + [good_entries(rev)[0]], "declares 3 entries")
    entries_case("duplicate_pair", lambda rev: [good_entries(rev)[0], good_entries(rev)[0]], "not exactly")
    entries_case("extra_file", lambda rev: good_entries(rev) + [("README", b"x")], "declares 3 entries")
    entries_case("directory_entry", lambda rev: good_entries(rev) + [("d/", b"")], "declares 3 entries")
    entries_case("directory_in_place", lambda rev: [good_entries(rev)[0], ("d/", b"")], "not exactly")
    entries_case("other_commit_name", lambda rev: good_entries("ee" * 20), "not exactly")
    entries_case("other_platform_name", lambda rev: good_entries(rev, "linux-arm64"), "not exactly")
    entries_case("bomb", lambda rev: [good_entries(rev)[0], (good_entries(rev)[1][0], b"0" * (8 << 20))], "bytes")

    def size_lie(rev):
        # The .sha256 entry declares 10 bytes in both headers but holds 5000 (deflated).
        z = bytearray(zip_of([good_entries(rev)[0], (good_entries(rev)[1][0], b"0" * 5000)]))
        name = good_entries(rev)[1][0].encode()
        for sig, off in ((b"PK\x03\x04", 22), (b"PK\x01\x02", 24)):
            at = 0
            while True:
                at = z.find(sig, at)
                if at < 0:
                    break
                fn_at = at + (30 if sig == b"PK\x03\x04" else 46)
                if z[fn_at:fn_at + len(name)] == name:
                    z[at + off:at + off + 4] = (10).to_bytes(4, "little")
                at += 4
        return bytes(z)

    art_case("size_lie", lambda rev, m: m.add_artifact("toolchain-linux-x86_64", size_lie(rev), head_sha=rev), "unreadable ZIP")
    art_case("not_a_zip", lambda rev, m: m.add_artifact("toolchain-linux-x86_64", b"not a zip", head_sha=rev), "no ZIP end record")
    entries_case("label_other_commit", lambda rev: good_entries(rev, data=relabel(good, "ee" * 20)), "would be refused by setup-pion's fetch")
    entries_case("bad_checksum", lambda rev: [good_entries(rev)[0], (good_entries(rev)[1][0], sha_line(b"other", good_entries(rev)[0][0]))], "staged ")
    # The artifact record.
    art_case("other_run", lambda rev, m: m.add_artifact("toolchain-linux-x86_64", zip_of(good_entries(rev)), run_id="778", head_sha=rev), "not this run")
    art_case("other_commit_run", lambda rev, m: m.add_artifact("toolchain-linux-x86_64", zip_of(good_entries(rev)), head_sha="ee" * 20), "was made for")
    art_case("wrong_name", lambda rev, m: m.add_artifact("toolchain-linux-arm64", zip_of(good_entries(rev)), head_sha=rev), "not toolchain-linux-x86_64")
    art_case("expired", lambda rev, m: m.add_artifact("toolchain-linux-x86_64", zip_of(good_entries(rev)), head_sha=rev, expired=True), "expired")
    art_case("digest_mismatch", lambda rev, m: m.add_artifact("toolchain-linux-x86_64", zip_of(good_entries(rev)), head_sha=rev,
                                                              digest="sha256:" + "0" * 64), "the server says")
    art_case("no_digest", lambda rev, m: m.add_artifact("toolchain-linux-x86_64", zip_of(good_entries(rev)), head_sha=rev, digest=None), "metadata field digest")
    art_case("metadata_404", lambda rev, m: "999999", "HTTP 404")
    art_case("id_not_a_number", lambda rev, m: "12; rm -rf /", "is not a number")
    # No artifact for a platform (its stage was skipped or failed): published the rest, rc 0.
    art_case("absent", lambda rev, m: None, "missing: darwin-arm64, linux-x86_64, windows", expect_fail=False)
    # Malformed records: one platform fails, the other is published (no crash of the whole run).
    for label, meta in (("run_is_list", {"workflow_run": [1]}), ("run_is_string", {"workflow_run": "x"}), ("run_is_int", {"workflow_run": 7}),
                        ("expired_is_string", {"expired": "false"}), ("digest_is_int", {"digest": 5}), ("run_id_is_string", {"workflow_run": {"id": "777", "head_sha": "x"}}),
                        ("run_id_is_bool", {"workflow_run": {"id": True, "head_sha": "x"}}),
                        ("meta_is_list", None)):
        if meta is None:
            def bad_list(rev, m):
                aid = m.add_artifact("toolchain-linux-x86_64", zip_of(good_entries(rev)), head_sha=rev)
                m.artifacts[aid] = ["not", "an", "object"]
                return aid
            art_case(label, bad_list, "not an object")
        else:
            art_case(label, lambda rev, m, meta=meta: m.add_artifact("toolchain-linux-x86_64", zip_of(good_entries(rev)), head_sha=rev, meta=meta),
                     "metadata" if "run_id" not in label else "wrong types")
    # The ZIP's end record, before zipfile indexes anything.
    def patched(rev, fn):
        z = bytearray(zip_of(good_entries(rev)))
        at = z.rfind(b"PK\x05\x06")
        fn(z, at)
        return bytes(z)

    def multi_disk(z, at):
        z[at + 4:at + 6] = (1).to_bytes(2, "little")

    def zip64_locator(z, at):
        z[at:at] = b"PK\x06\x07" + bytes(16)

    def trailing_junk(z, at):
        z.extend(b"junk")

    for label, fn, want in (("multi_disk", multi_disk, "multi-disk"), ("zip64", zip64_locator, "ZIP64"), ("junk_after_end", trailing_junk, "last 22 bytes")):
        art_case(label, lambda rev, m, fn=fn: m.add_artifact("toolchain-linux-x86_64", patched(rev, fn), head_sha=rev), want)

    def stdlib_zip(rev, comment=b"", zip64=False):
        """The two entries as zipfile writes them, with an end-record comment, and ZIP64 end
        records when asked (in a child process: the file-count limit is a module global)."""
        code = ("import io, sys, zipfile\n"
                "if sys.argv[2] == '1':\n    zipfile.ZIP_FILECOUNT_LIMIT = 1\n"
                "buf = io.BytesIO()\n"
                "with zipfile.ZipFile(buf, 'w', zipfile.ZIP_DEFLATED) as zf:\n"
                "    for n in sys.argv[3:]:\n        zf.writestr(n, b'x' * 10)\n"
                "    zf.comment = bytes.fromhex(sys.argv[1])\n"
                "sys.stdout.buffer.write(buf.getvalue())\n")
        names = [n for n, _ in good_entries(rev)]
        return subprocess.run([PY, "-c", code, comment.hex(), "1" if zip64 else "0", *names], capture_output=True, check=True, timeout=30).stdout

    z64 = stdlib_zip("ab" * 20, zip64=True)
    check("tc.publish.stdlib_zip64_has_locator", z64[-42:-38] == b"PK\x06\x07", z64[-42:-38])
    for label, comment, zip64, want in (("comment_1", b"c", False, "last 22 bytes"), ("comment_max_zip64", b"c" * 65535, True, "last 22 bytes"),
                                        ("zip64_no_comment", b"", True, "ZIP64")):
        art_case(label, lambda rev, m, c=comment, z=zip64: m.add_artifact("toolchain-linux-x86_64", stdlib_zip(rev, c, z), head_sha=rev), want)
    # Without a comment, the form upload-artifact makes (checked on real artifacts) gets through.
    zdir0 = tempfile.mkdtemp(dir=tmp, prefix="ztrail-")
    write(os.path.join(zdir0, "a.zip"), stdlib_zip("cd" * 20))
    ct0 = load_module(PUBLISHER, "ci_toolchain_trailer")
    try:
        ct0.check_zip_trailer(os.path.join(zdir0, "a.zip"), "1")
        plain = "accepted"
    except ct0.Fail as e:
        plain = str(e)
    check("tc.publish.stdlib_zip_no_comment_ok", plain == "accepted", plain)
    entries_case("three_entries", lambda rev: good_entries(rev) + [("c", b"c")], "declares 3 entries")
    # A signed store URL never reaches the log, whatever fails on the second hop.
    for label, kw in (("store_500", {"store_fault": "500"}), ("store_truncated", {"store_fault": "truncate"}), ("store_stalled", {"store_fault": "stall"}),
                      ("store_refused_redirect", {"location": "http://198.51.100.1/blob/1?sig=SECRETSIGREFUSED&se=1"})):
        art_case(label, lambda rev, m, kw=kw: m.add_artifact("toolchain-linux-x86_64", zip_of(good_entries(rev)), head_sha=rev, **kw), "GET ")

    def stalled_upload_isolated():
        sm = MockGitHub()
        try:
            n6 = f"pion-{head}-linux-x86_64.tar.gz"
            sm.add_asset(sm.rel(head), n6, relabel(good, head))  # archive there, checksum missing
            sm.upload_stall.add(n6 + ".sha256")
            aid = sm.add_artifact("toolchain-linux-x86_64", zip_of([(n6, relabel(good, head)), (n6 + ".sha256", sha_line(relabel(good, head), n6))]), head_sha=head)
            work6 = tempfile.mkdtemp(dir=tmp, prefix="stall-")
            pub6, _ = pub_repo(work6, head)

            def attempt(d):
                n0 = sm.stalled_uploads
                t0 = time.time()
                st, _ = run_publish(work6, pub6, sm, head, artifacts={"linux-x86_64": aid}, extra_args=["--deadline-s", str(d)],
                                    extra_env={"JOB_START_EPOCH": str(int(time.time()))})
                return st, time.time() - t0, sm.stalled_uploads > n0

            res, ds = until_reached("tc.publish.stalled_upload", attempt, lambda r: r[2], 2)
            if res is None:
                sm.upload_stall.clear()
                return
            st, dt, _ = res
            check("tc.publish.watchdog_stops_stalled_upload", st.returncode == 1 and "stopped by the watchdog" in st.stdout and dt < ds + BACKSTOP_S,
                  (ds, round(dt, 1), st.stdout[-300:], st.stderr[-300:]))
            sm.upload_stall.clear()
        finally:
            sm.close()

    hung_build = hung_build_test(tmp, mock)

    def injected():
        if os.environ.get("SETUP_PION_TEST_INJECT") == "subthread":  # reverse check: must turn the run red
            raise subprocess.TimeoutExpired("injected", 1)

    # Run hung_build, stalled_upload and all independent artifact-rejection cases concurrently.
    parallel(hung_build, stalled_upload_isolated, *art_tasks, injected, width=4)

    # The good case through the same path (and the store saw no token on the second hop).
    entries_case_ok = []
    case_no[0] += 1
    rev_ok = ("%02x" % case_no[0]) * 20
    work_ok = tempfile.mkdtemp(dir=tmp, prefix="art-ok-")
    pub_ok, _ = pub_repo(work_ok, rev_ok)
    aid_x = mock.add_artifact("toolchain-linux-x86_64", zip_of(good_entries(rev_ok)), head_sha=rev_ok)
    n_store = len(mock.storage.headers)
    r, children = run_publish(work_ok, pub_ok, mock, rev_ok, artifacts={"linux-x86_64": aid_x})
    check("tc.publish.artifact_ok", r.returncode == 0 and children == [] and mock.asset(f"pion-{rev_ok}-linux-x86_64.tar.gz") is not None
          and len(mock.storage.headers) > n_store and all("Authorization" not in h for h in mock.storage.headers[n_store:]), r.stdout + r.stderr)
    # --dist is only for --dry-run; GITHUB_SHA must be the checkout's HEAD.
    r, _ = run_publish(work_ok, pub_ok, mock, rev_ok, artifacts={}, extra_args=["--dist", tmp])
    check("tc.publish.dist_needs_dry_run", r.returncode == 1 and "--dist is for --dry-run only" in r.stdout, r.stdout)
    r, _ = run_publish(work_ok, pub_ok, mock, rev_ok, artifacts={}, extra_env={"GITHUB_SHA": other})
    check("tc.publish.github_sha_is_head", r.returncode == 1 and f"is not the checked-out commit {rev_ok}" in r.stdout, r.stdout)
    # --dry-run checks a local stage directory without a token and uploads nothing.
    d = tempfile.mkdtemp(dir=tmp, prefix="pubdist-")
    for n, data in good_entries(head):
        write(os.path.join(d, n), data)
    write(os.path.join(d, "notes.txt"), b"x")
    n0 = len(mock.requests)
    r = py_run([PY, PUBLISHER, "publish", "--dry-run", "--dist", d], env=publisher_env(GITHUB_SHA=head), timeout=60)
    check("tc.publish.dry_run", r.returncode == 0 and "pass the static checks, nothing uploaded" in r.stdout and "notes.txt" in r.stdout
          and len(mock.requests) == n0, r.stdout + r.stderr)

    # P9d. The hand-off rule: the artifact upload and the rest of the job must fit in 180 s by
    # measured bounds. Exact boundaries per platform, and the constants the docs quote.
    ct = load_module(PUBLISHER, "ci_toolchain_budget")
    want_budget = {"darwin-arm64": (152, 157, 8), "linux-x86_64": (154, 160, 5), "linux-arm64": (154, 157, 8),
                   "windows-x86_64": (145, 156, 9), "windows-arm64": (126, 152, 13)}
    for plat, (sb, hb, post) in want_budget.items():
        check(f"tc.budget.{plat}", (ct.start_by(plat), ct.handoff_by(plat), ct.POST_ALLOWANCE[plat]) == (sb, hb, post)
              and ct.handoff_ok(hb, plat) and not ct.handoff_ok(hb + 1, plat)
              and hb + ct.UPLOAD_ALLOWANCE + post + ct.HANDOFF_MARGIN == ct.JOB_CAP, (ct.start_by(plat), ct.handoff_by(plat)))
    doc = open(os.path.join(REPO, "docs", "ci-template.md"), encoding="utf-8").read()
    names = {"darwin-arm64": "macOS ARM64", "linux-x86_64": "Linux x86_64", "linux-arm64": "Linux ARM64",
             "windows-x86_64": "Windows x86_64", "windows-arm64": "Windows ARM64"}
    missing = [plat for plat, (sb, hb, post) in want_budget.items()
               if f"| {names[plat]} | {sb} s | {hb} s | {post} s |" not in doc]
    check("tc.budget.docs_quote_the_constants", missing == [] and f"+ {ct.UPLOAD_ALLOWANCE} s" in doc and f"+ {ct.HANDOFF_MARGIN} s ≤ {ct.JOB_CAP} s" in doc
          and f"ends `publish` at {ct.PUBLISH_DEADLINE} s" in doc and f"by {ct.PUBLISH_DEADLINE + ct.GRACE_S} s" in doc, missing)
    # End to end: a stage that ends in time hands off (handoff=true); one that ends too late
    # stages but does not (handoff=false, a notice, rc 0).
    for label, epoch_ago, want_out in (("in_time", 0, "handoff=true"), ("too_late", 200, "handoff=false")):
        gpath = os.path.join(tempfile.mkdtemp(dir=tmp, prefix=f"handoff-{label}-"), "github_output")
        _, _, st, _, _ = stage_dir(tmp, head, ("Linux", "X64"), good, extra_env={"JOB_START_EPOCH": str(int(time.time()) - epoch_ago), "GITHUB_OUTPUT": gpath},
                                   extra_args=["--start-by", "999", "--deadline-s", "999"])
        lines = open(gpath).read().splitlines() if os.path.exists(gpath) else []
        gout = [ln for ln in lines if ln.startswith("handoff=")]
        reason = [ln for ln in lines if ln.startswith("reason=")]
        want_reason = "reason=handed off: staged " if label == "in_time" else "reason=not handed off: staged "
        check(f"tc.stage.handoff_{label}", st.returncode == 0 and gout == [want_out]
              and len(reason) == 1 and reason[0].startswith(want_reason)
              and (("::notice title=toolchain not handed off::linux-x86_64" in st.stdout) == (label == "too_late")), (lines, st.stdout[-400:], st.stderr[-300:]))
    # A stage that reaches its step past the start gate says so in its `reason` output (rc 1: the
    # step is continue-on-error), and toolchain-publish's summary quotes it.
    gpath = os.path.join(tempfile.mkdtemp(dir=tmp, prefix="handoff-late-"), "github_output")
    _, _, st, _, _ = stage_dir(tmp, head, ("Linux", "X64"), good, extra_env={"JOB_START_EPOCH": str(int(time.time()) - 200), "GITHUB_OUTPUT": gpath},
                               extra_args=["--start-by", "100"])
    lines = open(gpath).read().splitlines() if os.path.exists(gpath) else []
    check("tc.stage.late_reason", st.returncode == 1 and len(lines) == 1
          and re.fullmatch(r"reason=not started: 2\d\ds into the job, start gate 100s", lines[0]) is not None, (lines, st.stdout[-300:]))

    # P9e. The job summary of toolchain-publish: every platform, handed off or not, published or
    # why not, and a warning for each platform without a package.
    sumdir = tempfile.mkdtemp(dir=tmp, prefix="summary-")
    env = {"GITHUB_STEP_SUMMARY": os.path.join(sumdir, "summary.md"),
           ct.artifact_env("linux-x86_64"): "11", ct.artifact_env("darwin-arm64"): "12",
           ct.STAGE_ENV + "LINUX_X86_64": "handed off: staged 111s into the job",
           ct.STAGE_ENV + "DARWIN_ARM64": "handed off: staged 58s into the job",
           # packaged and handed to its upload, which failed: no artifact ID came back
           ct.STAGE_ENV + "LINUX_ARM64": "handed off: staged 49s into the job",
           ct.STAGE_ENV + "WINDOWS_ARM64": "not started: 119s into the job, start gate 116s",
           ct.STAGE_ENV + "WINDOWS_X86_64": "failure"}
    rev = "ab" * 20
    said = []
    ct.report_platforms(rev, {"linux-x86_64": "published", "darwin-arm64": "failed: bad | digest\nx",
                              "linux-arm64": "not handed off", "windows-arm64": "not handed off",
                              "windows-x86_64": "not handed off"}, env, said.append)
    summ = open(env["GITHUB_STEP_SUMMARY"]).read()
    want_rows = ["| linux-x86_64 | yes | yes | yes |  |",
                 "| darwin-arm64 | yes | yes | no | failed: bad digest x |",
                 "| linux-arm64 | yes | no | no | packaged and handed to its artifact upload, which returned no artifact ID (that upload step failed) |",
                 "| windows-arm64 | no | no | no | not started: 119s into the job, start gate 116s |",
                 "| windows-x86_64 | no | no | no | stage failed (an error or its watchdog: see the bootstrap job's log) |"]
    warned = [ln for ln in said if ln.startswith("::warning title=toolchain not published by this run::")]
    check("tc.publish.summary_table", all(r in summ for r in want_rows) and f"### Prebuilt toolchains of {rev}, this run" in summ
          and len(warned) == 4 and not any("linux-x86_64" in w for w in warned), (summ, warned))
    # A platform whose job never reached its stage step (empty output).
    said = []
    ct.report_platforms(rev, {}, {}, said.append)
    check("tc.publish.summary_no_stage", any("| linux-arm64 | no | no | no | no stage (the bootstrap job did not reach its stage step) |" in x for x in said), said)

    # The entry size cap of the ZIP reader holds even if a reader yields more than declared.
    rz = "cd" * 20
    zdir = tempfile.mkdtemp(dir=tmp, prefix="zcap-")
    zpath = os.path.join(zdir, "a.zip")
    zn = f"pion-{rz}-linux-x86_64.tar.gz"
    write(zpath, zip_of([(zn, b"x" * 10), (zn + ".sha256", b"y" * 10)]))
    real_zf = ct.zipfile

    class Greedy:
        def __init__(self, f):
            self.f = f

        def read(self, k=-1):
            return b"0" * k  # one byte past the cap, whatever the entry holds

        def __enter__(self):
            return self

        def __exit__(self, *a):
            self.f.close()

    class ZipShim:
        BadZipFile, LargeZipFile = real_zf.BadZipFile, real_zf.LargeZipFile

        class ZipFile(real_zf.ZipFile):
            def open(self, *a, **k):
                return Greedy(real_zf.ZipFile.open(self, *a, **k))

    ct.zipfile = ZipShim
    os.mkdir(os.path.join(zdir, "pkg"))
    try:
        ct.read_artifact_zip(zpath, "1", rz, "linux-x86_64", os.path.join(zdir, "pkg"))
        capped = "no error"
    except ct.Fail as e:
        capped = str(e)
    finally:
        ct.zipfile = real_zf
    check("tc.publish.zip_entry_read_capped", "is over" in capped and os.listdir(os.path.join(zdir, "pkg")) == [], capped)
    # Redaction is total and also covers text that quotes only a request path with its query.
    sp_ = load_module(SCRIPT, "setup_pion_redact")
    cases = {"https://h:99999/p?sig=SECRETSIG1": sp_.REDACTED_URL, "https://h:abc/p?sig=SECRETSIG2": sp_.REDACTED_URL,
             "https://u:pw@h:8443/a/b?sig=SECRETSIG3#f": "https://h:8443/a/b", "http://[::1]:8080/x?sig=SECRETSIG4": "http://[::1]:8080/x"}
    got = {u: sp_.redact_url(u) for u in cases}
    txt = sp_.redact_text("GET /blob/5?sig=SECRETSIG5&se=1 failed: <urlopen error https://h:99999/x?sig=SECRETSIG6> is it? yes")
    check("tc.redact.total", got == cases and "SECRETSIG" not in txt and "is it? yes" in txt, (got, txt))

    # P10. Budget: never started late (stalled_upload, hung_build and injected ran with art_tasks above).
    late = py_run([PY, PUBLISHER, "stage", "--pionc", "/nonexistent/pionc"], env=publisher_env(JOB_START_EPOCH=str(int(time.time()) - 200)), timeout=30)
    check("tc.stage.late_skip", late.returncode == 1 and "toolchain not staged" in late.stdout, late.stdout + late.stderr)

    # P10b. Overlapping stage outer timeout (scripts/ci-stage-result.py): derived from the same
    # handoff_by/GRACE_S budget as ci-toolchain.py instead of a fixed 45 s cap.
    sr_path = os.path.join(REPO, "scripts", "ci-stage-result.py")
    sr = load_module(sr_path, "ci_stage_result")

    def fake_tc(start, plat):
        return {"job_start": lambda: start, "host_platform": lambda: plat,
                "handoff_by": ct.handoff_by, "GRACE_S": ct.GRACE_S}

    budget_cases = (
        ("win_arm64_early", 1000, "windows-arm64", 1069, 88.0),
        ("win_arm64_late", 1000, "windows-arm64", 1125, 32.0),
        ("darwin_arm64", 1000, "darwin-arm64", 1145, 17.0),
        ("past_handoff_by", 1000, "windows-arm64", 1160, 1.0),
        ("no_job_start", None, "windows-arm64", 1100, 63.0),
    )
    got_t = {name: sr.stage_timeout_s(fake_tc(start, plat), now)
             for name, start, plat, now, _ in budget_cases}
    want_t = {name: want for name, _, _, _, want in budget_cases}
    all_capped = all(
        60 + sr.stage_timeout_s(fake_tc(1000, plat), 1060) == ct.handoff_by(plat) + ct.GRACE_S + 2.0 < ct.JOB_CAP
        for plat in ct.PLATFORMS
    )
    check("tc.stage_result.timeout_budget", got_t == want_t and all_capped, (got_t, want_t, all_capped))

    # Outer timeout backstop: a child that hangs (even after writing a stale handoff=true) is
    # stopped cleanly without a traceback, writes a clear reason, and handoff() stays fail-open.
    sdir = tempfile.mkdtemp(dir=tmp, prefix="stage-result-timeout-")
    os.mkdir(os.path.join(sdir, "scripts"))
    write(os.path.join(sdir, "scripts", "ci-toolchain.py"), (
        "import os, time\n"
        f"GRACE_S = {ct.GRACE_S}\n"
        "def job_start(): return int(os.environ['JOB_START_EPOCH'])\n"
        "def host_platform(): return 'windows-arm64'\n"
        f"def handoff_by(p): return {ct.handoff_by('windows-arm64')}\n"
        "def handoff_ok(e, p): return True\n"
        "def write_output(k, v): write_outputs({k: v})\n"
        "def write_outputs(d):\n"
        "    with open(os.environ['GITHUB_OUTPUT'], 'a', encoding='utf-8') as f:\n"
        "        f.write(''.join(f'{k}={v}\\n' for k, v in d.items()))\n"
        "if __name__ == '__main__':\n"
        "    write_outputs({'handoff': 'true', 'reason': 'stale'})\n"
        "    time.sleep(10)\n"
    ).encode("utf-8"))
    s_out = os.path.join(sdir, "stage.outputs")
    h_out = os.path.join(sdir, "handoff.outputs")
    t0 = time.time()
    r_run = subprocess.run([PY, sr_path, "fake-pionc"], cwd=sdir, capture_output=True, text=True, timeout=10,
                           env=dict(os.environ, JOB_START_EPOCH=str(int(time.time()) - 200), GITHUB_OUTPUT=s_out))
    dt = time.time() - t0
    s_txt = open(s_out, encoding="utf-8").read() if os.path.exists(s_out) else ""
    write(os.path.join(sdir, "stage.status"), f"{r_run.returncode}\n".encode("utf-8"))
    r_hand = subprocess.run([PY, sr_path], cwd=sdir, capture_output=True, text=True, timeout=10,
                            env=dict(os.environ, JOB_START_EPOCH=str(int(time.time()) - 200), GITHUB_OUTPUT=h_out))
    h_txt = open(h_out, encoding="utf-8").read() if os.path.exists(h_out) else ""
    check("tc.stage_result.timeout_fail_open",
          r_run.returncode == 124 and dt < 5.0 and "Traceback" not in r_run.stdout + r_run.stderr
          and s_txt == "reason=stage timed out after 1s (outer guard)\n"
          and r_hand.returncode == 0 and h_txt == "reason=stage timed out after 1s (outer guard)\n",
          (r_run.returncode, round(dt, 2), r_run.stdout, r_run.stderr, s_txt, r_hand.returncode, h_txt))


def fetch_tests(tmp, mock):
    """setup-pion `mode: fetch` on this host's own platform (Windows: zip + a real pionc.exe)."""
    def an(r):
        return f"pion-{r}-{HOST_PLAT}{HOST_EXT}"

    def serve(r, data, published=False):
        """Make `data` the asset of `r`: published in its shard release (downloads 302 to the
        object store) or served directly."""
        if published:
            mock.add_asset(mock.rel(r), an(r), data)
            mock.add_asset(mock.rel(r), an(r) + ".sha256", sha_line(data, an(r)))
        else:
            mock.extra[("ci-toolchains-" + r[0], an(r))] = data
            mock.extra[("ci-toolchains-" + r[0], an(r) + ".sha256")] = sha_line(data, an(r))

    def tree(d):
        return sorted(os.path.relpath(os.path.join(dp, n), d) for dp, ds, ns in os.walk(d) for n in ns + ds) if os.path.isdir(d) else None

    slow = 2 if WIN else 1  # process start-up and loopback connects are slower on Windows runners
    runner_temp = os.path.join(tmp, "runner_temp_shared")
    os.makedirs(runner_temp, exist_ok=True)

    def leftovers():
        return [n for n in os.listdir(runner_temp) if n.startswith(("pion-toolchain-", ".pion-fetch-"))]

    def miss(label, inputs, want_reason, want_warning=None, max_s=None, **e):
        d = inputs.pop("_dir", None)
        if d is None and "toolchain-dir" not in inputs:
            d = os.path.join(tmp, f"case-miss-{label}", "tc")
        inputs = dict({"pion-rev": newest}, **inputs)
        if d:
            inputs["toolchain-dir"] = d
        before = tree(d) if d else None
        t0 = time.time()
        r = fetch(tmp, inputs, _URL=e.pop("_URL", mock.url), **e)
        dt = time.time() - t0
        check(f"tc.miss.{label}.rc", r.proc.returncode == 0, r.log)
        check(f"tc.miss.{label}.hit_false", r.out.get("toolchain-hit") == "false" and r.out.get("pionc") == "" and r.out.get("toolchain-source") == "none", r.out)
        check(f"tc.miss.{label}.reason", want_reason in r.out.get("miss-reason", ""), r.out.get("miss-reason"))
        if d:
            check(f"tc.miss.{label}.dir_untouched", tree(d) == before, (before, tree(d)))
        check(f"tc.miss.{label}.no_path", not os.path.exists(r.gpath) or not open(r.gpath).read().strip(), "GITHUB_PATH written")
        if want_warning:
            check(f"tc.miss.{label}.warning", want_warning in r.log, r.log)
        if max_s:
            check(f"tc.miss.{label}.bounded", dt < max_s * slow + BACKSTOP_S, f"{dt:.1f}s")
        return r

    rev = "9a" * 20
    try:
        good = commit_pkg(rev)
    except RuntimeError as e:
        check("tc.fetch.stand_in_pionc", False, str(e))
        return
    newest = "f5" * 20
    serve(rev, good, published=True)

    # Misses with a server behind them: independent (one asset each), so they run side by side.
    def rv(label):
        return hashlib.sha1(label.encode()).hexdigest()

    for label, fault in (("checksum", None), ("truncated", "truncate"), ("timeout", "stall"), ("trickle", "trickle"), ("http500", "500")):
        serve(rv(label), good)
        if fault:
            mock.faults[an(rv(label))] = fault
    mock.extra[("ci-toolchains-" + rv("checksum")[0], an(rv("checksum")) + ".sha256")] = sha_line(b"tampered", an(rv("checksum")))
    for label, kw in (("unsafe_traversal", {"extra": [(f"pion-0.1.0-g{rv('unsafe_traversal')[:12]}-{HOST_PLAT}/../../evil", b"x", 0o644)]}),
                      ("missing_runtime", {"skip": ("lib/libpionrt.a",)}),
                      ("missing_simd_runtime", {"skip": ("lib/libpionrt_simd.a",)}),
                      ("bad_candidate", {"mode": "fail-run"}),
                      ("hang", {"mode": "hang"}), ("orphan", {"mode": "orphan"})):
        serve(rv(label), commit_pkg(rv(label), **kw))
    dead = http.server.HTTPServer(("127.0.0.1", 0), http.server.BaseHTTPRequestHandler)
    dead_port = dead.server_address[1]
    dead.server_close()
    empty = os.path.join(tmp, "case-empty-bad", "tc")
    os.makedirs(empty)
    piddir = os.path.join(tmp, "pids")
    os.makedirs(piddir, exist_ok=True)
    W = "::warning title=setup-pion: no prebuilt toolchain::"
    # Long enough for the stand-in to start (and write its pid) on a loaded runner: the Windows
    # E2E job runs this next to a dozen compiler-heavy background steps on 4 vCPUs.
    HANG_ST = "5" if WIN else "3"
    # Hung self-tests ("hang"; "orphan": the stand-in exits at once while its child keeps the output
    # pipe open and sleeps) really start, are killed with their whole tree (POSIX: the process group;
    # Windows: the job object), and say "timed out".
    cases = [
        ("404", {"pion-rev": "9" * 40}, "HTTP 404", "::notice title=setup-pion: no prebuilt toolchain::", None, {}),
        ("checksum", {"pion-rev": rv("checksum")}, "checksum mismatch", "::warning title=setup-pion: toolchain checksum mismatch::", None, {}),
        ("truncated", {"pion-rev": rv("truncated")}, "connection closed after", W, None, {}),
        ("timeout", {"pion-rev": rv("timeout"), "fetch-timeout-s": "1"}, "", W, 6, {}),
        ("trickle", {"pion-rev": rv("trickle"), "fetch-timeout-s": "1", "self-test-timeout-s": "1"}, "", W, 6, {}),
        ("http500", {"pion-rev": rv("http500")}, "HTTP 500", "::warning", None, {}),
        ("refused", {}, "network error", "::warning", None, {"_URL": f"http://127.0.0.1:{dead_port}"}),
        ("unsafe_traversal", {"pion-rev": rv("unsafe_traversal")}, "archive", "::warning", None, {}),
        ("missing_runtime", {"pion-rev": rv("missing_runtime")}, "missing lib/libpionrt.a", "::warning", None, {}),
        ("missing_simd_runtime", {"pion-rev": rv("missing_simd_runtime")}, "missing lib/libpionrt_simd.a", "::warning", None, {}),
        # A candidate failing its self-test: nothing installed (an empty given directory stays empty).
        ("bad_candidate_empty_dir", {"pion-rev": rv("bad_candidate"), "_dir": empty}, "self-test `run` exited 1", "::warning", None, {}),
        ("bad_candidate_fresh_dir", {"pion-rev": rv("bad_candidate")}, "self-test `run` exited 1", "::warning", None, {}),
        ("hang_selftest", {"pion-rev": rv("hang"), "fetch-timeout-s": "5", "self-test-timeout-s": HANG_ST}, "timed out", "::warning", int(HANG_ST) + 6,
         {"SETUP_PION_TEST_PIDDIR": piddir}),
        ("orphan_selftest", {"pion-rev": rv("orphan"), "fetch-timeout-s": "5", "self-test-timeout-s": HANG_ST}, "timed out", "::warning", int(HANG_ST) + 6,
         {"SETUP_PION_TEST_PIDDIR": piddir}),
    ]
    def case_fn(label, inputs, reason, warning, max_s, e):
        def f():
            miss(label, inputs, reason, warning, max_s, **e)
        f.__name__ = f"tc.miss.{label}"
        return f

    def version_only():
        fv = fetch(tmp, {"pion-rev": rv("bad_candidate"), "toolchain-dir": os.path.join(tmp, "case-version-only", "tc"), "self-test": "version"},
                   _URL=mock.url)
        check("tc.selftest_version_only_hit", fv.out.get("toolchain-hit") == "true", fv.log)

    if WIN_SUBSET:
        cases = [c for c in cases if c[0] in ("hang_selftest", "orphan_selftest")]
    parallel(*(case_fn(*c) for c in cases), *(() if WIN_SUBSET else (version_only,)), width=8)
    for mode in ("hang", "orphan"):
        pid_file = os.path.join(piddir, mode + ".pid")
        pid = read_pid_file(pid_file)
        check(f"tc.miss.{mode}_selftest.stand_in_started", pid is not None, os.listdir(piddir))
        check(f"tc.miss.{mode}_selftest.tree_killed", pid is not None and gone_within(pid), f"{mode}: pid {pid} still running")

    def no_request_misses():
        # Before any request: nothing that names `newest` (never served) reaches the server.
        miss("platform", {"platform": "plan9-mips"}, "no prebuilt toolchain for platform `plan9-mips`")
        miss("platform_runner", {}, "no prebuilt toolchain for platform `darwin-x86_64`", RUNNER_OS="macOS", RUNNER_ARCH="X64")
        miss("bad_rev", {"pion-rev": "main"}, "not a full 40-hex commit SHA")
        miss("short_rev", {"pion-rev": newest[:12]}, "not a full 40-hex commit SHA")
        miss("no_rev", {"pion-rev": ""}, "no pion-rev")
        miss("bad_timeout", {"fetch-timeout-s": "soon"}, "must be integers")
        # Anything already in toolchain-dir (a toolchain of any rev, the caller's files): never used,
        # replaced or deleted, and no download is even tried.
        for label, content in (("other_toolchain", "bin/pionc" + EXE), ("any_file", "notes.txt")):
            d = os.path.join(tmp, f"tc-nonempty-{label}")
            write(os.path.join(d, content), b"not this fetch's")
            miss(f"nonempty_{label}", {"_dir": d}, "must not exist or be empty")
        check("tc.miss.no_network_for_invalid_input", not [r for r in mock.requests if newest in r[1] or "main" in r[1]],
              [r for r in mock.requests if newest in r[1]])

    def hit_then_no_reuse():
        # Hit: checksum verified (through the redirect), unpacked and self-tested in private staging in
        # an empty environment, moved into place with one rename; bin/ on PATH; an upper-case PION_REV
        # names the same asset. Then the same directory again: non-empty, a miss without a request.
        tdir = os.path.join(tmp, "case-hit", "tc")
        f1 = fetch(tmp, {"pion-rev": rev.upper(), "toolchain-dir": tdir}, _URL=mock.url,
                   PION_QBE="/nonexistent/qbe", PION_RT_LIB="/nonexistent/libpionrt.a")
        o = f1.out
        pionc = os.path.join(tdir, "bin", "pionc" + EXE)
        check("tc.fetch.rc", f1.proc.returncode == 0, f1.log)
        check("tc.fetch.hit", o.get("toolchain-hit") == "true" and o.get("toolchain-source") == "download", (o.get("miss-reason"), f1.log[-1500:]))
        check("tc.fetch.pionc", o.get("pionc") == pionc and os.path.isfile(pionc), o)
        check("tc.fetch.url", o.get("toolchain-url") == f"{mock.url}/releases/download/ci-toolchains-9/{an(rev)}", o)
        check("tc.fetch.path", open(f1.gpath).read().strip() == os.path.join(tdir, "bin") if os.path.exists(f1.gpath) else False, "GITHUB_PATH")
        calls = read_lines(os.path.join(tdir, "calls.log"))
        check("tc.fetch.selftest_ran", [c.split("|")[0] for c in calls] == ["--version --json", "init hello", "run"], calls)
        check("tc.fetch.selftest_zero_env", calls and all("|qbe=|rt=|cas=" in c and os.path.normcase(c.split("|cas=")[1]).startswith(os.path.normcase(tempfile.gettempdir())) for c in calls), calls)
        again = fetch(tmp, {"pion-rev": rev, "toolchain-dir": tdir}, _URL=mock.url)
        check("tc.fetch.no_reuse", again.out.get("toolchain-hit") == "false" and "must not exist or be empty" in again.out.get("miss-reason", ""), again.out)

    def default_dirs():
        # Without toolchain-dir: a new directory under RUNNER_TEMP on every call; none left after a miss.
        d1 = fetch(tmp, {"pion-rev": rev}, _URL=mock.url, RUNNER_TEMP=runner_temp).out.get("toolchain-dir", "")
        d2 = fetch(tmp, {"pion-rev": rev}, _URL=mock.url, RUNNER_TEMP=runner_temp).out.get("toolchain-dir", "")
        check("tc.fetch.default_dir_fresh", d1 and d2 and d1 != d2 and all(os.path.dirname(x) == runner_temp and os.path.isfile(os.path.join(x, "bin", "pionc" + EXE)) for x in (d1, d2)), (d1, d2))
        before = set(leftovers())
        fetch(tmp, {"pion-rev": "9" * 40}, _URL=mock.url, RUNNER_TEMP=runner_temp)
        check("tc.fetch.default_dir_removed_on_miss", set(leftovers()) == before, sorted(set(leftovers()) - before))

    def empty_dir_filled():
        empty_ok = os.path.join(tmp, "case-empty-ok", "tc")
        os.makedirs(empty_ok)
        fe = fetch(tmp, {"pion-rev": rev, "toolchain-dir": empty_ok}, _URL=mock.url)
        check("tc.fetch.empty_dir_filled", fe.out.get("toolchain-hit") == "true" and os.path.isfile(os.path.join(empty_ok, "bin", "pionc" + EXE)), fe.log)

    def tags():
        # Tags are not taken (not even one like v0.1.0-g47e63e6e579a whose package directory would
        # look like a commit's): a miss before any request, even with a tagged release served.
        n0 = len(mock.requests)
        for tag in ("v0.1.0", "v0.1.0-g47e63e6e579a"):
            tn = f"pion-{tag[1:]}-{HOST_PLAT}{HOST_EXT}"
            served = commit_pkg("47e63e6e579a" + "0" * 28)
            mock.extra[(tag, tn)] = served
            mock.extra[(tag, tn + ".sha256")] = sha_line(served, tn)
            miss(f"tag_{tag}", {"pion-rev": tag}, "not a full 40-hex commit SHA")
        check("tc.miss.tag_no_request", not [r for r in mock.requests[n0:] if "/v0.1.0" in r[1]], mock.requests[n0:])

    def identity():
        # A valid package of another commit or platform under the requested URL, with a matching
        # .sha256 (a misnamed upload, a misconfigured mirror): a miss with a warning, never a hit.
        other_plat = "linux-arm64" if HOST_PLAT != "linux-arm64" else "linux-x86_64"
        other_rev = "0e" * 20
        bad = {
            "other_commit": (commit_pkg(other_rev), "wrong package: it holds 'pion-0.1.0-g0e0e0e0e0e0e-"),
            "other_commit_dir_only": (commit_pkg(rv("other_commit_dir_only"), top_rev=other_rev), "wrong package: it holds"),
            "other_platform_dir": (commit_pkg(rv("other_platform_dir"), top_plat=other_plat), "wrong package: it holds"),
            "no_manifest": (commit_pkg(rv("no_manifest"), manifest=None), "wrong package: it has no pion-package.json"),
            "manifest_other_commit": (commit_pkg(rv("manifest_other_commit"), manifest={"commit": other_rev, "platform": HOST_PLAT}),
                                      "pion-package.json names commit '0e0e"),
            "manifest_other_platform": (commit_pkg(rv("manifest_other_platform"), manifest={"commit": rv("manifest_other_platform"), "platform": other_plat}),
                                        f"platform '{other_plat}'"),
            "manifest_not_json": (commit_pkg(rv("manifest_not_json"), manifest="nope"), "pion-package.json"),
            # Name and manifest right, but the compiler is for another target (the x86_64 build
            # packaged as arm64, say): the self-test's `target` check refuses it.
            "other_target": (commit_pkg(rv("other_target"), target="rv64"), "wrong package: pionc reports target 'rv64', not"),
            # The three versions must agree: directory X.Y.Z-g<sha12>, manifest, compiler X.Y.Z.
            "manifest_other_version": (commit_pkg(rv("manifest_other_version"), manifest={"commit": rv("manifest_other_version"), "platform": HOST_PLAT,
                                                                                        "version": "0.9.0-g" + rv("manifest_other_version")[:12]}),
                                       "version '0.9.0-g"),
            "compiler_other_version": (commit_pkg(rv("compiler_other_version"), version="0.2.0"), "wrong package: pionc reports version '0.2.0', not the package's 0.1.0"),
            "manifest_oversize": (commit_pkg(rv("manifest_oversize"), manifest=json.dumps({"commit": rv("manifest_oversize"), "platform": HOST_PLAT,
                                                                                         "version": "0.1.0-g" + rv("manifest_oversize")[:12]}).encode() + b" " * 4096),
                                  "over 4096 bytes"),
        }
        fns = []
        if WIN_SUBSET:
            bad = {k: v for k, v in bad.items() if k == "manifest_other_platform"}
        else:
            # Downloads over HTTPS only (plain HTTP only to loopback), first URL and every hop:
            # a non-loopback http repo URL is refused before connecting; a redirect to plain HTTP
            # (an HTTPS -> HTTP downgrade in production) is refused at that hop.
            fns.append(lambda: miss("http_first_hop", {"pion-rev": rev}, "downloads use HTTPS only", "::warning", _URL="http://198.51.100.1/o/r"))
            serve(rv("redirect_http"), good)
            mock.faults[an(rv("redirect_http")) + ".sha256"] = "redirect_http"
            fns.append(lambda: miss("redirect_downgrade", {"pion-rev": rv("redirect_http")}, "downloads use HTTPS only", "::warning"))
        for label, (data, want) in bad.items():
            r_ = rv(label)
            serve(r_, data)

            def f(label=label, r_=r_, want=want):
                miss(f"identity_{label}", {"pion-rev": r_}, want, "::warning")
            f.__name__ = f"tc.identity.{label}"
            fns.append(f)
        parallel(*fns, width=4)

    def store_faults():
        # cmd_fetch never logs the object store's signed URL (its query string), whatever fails
        # after the redirect to it: a refused further hop, a 500, a stall. Stdout, stderr (the
        # annotations included) and the outputs file are all checked for the marker.
        for label, fault, want, extra in (("store_refused_hop", "redirect_http", "downloads use HTTPS only", {}),
                                          ("store_500", "500", "HTTP 500", {}),
                                          ("store_stall", "stall", "", {"fetch-timeout-s": "3"})):
            r_ = rv(label)
            serve(r_, good, published=True)
            mock.storage.faults[mock.asset(an(r_))["id"]] = fault
            r = miss(label, dict({"pion-rev": r_}, **extra), want, "::warning")
            if fault == "stall":  # the per-read wait or the fetch deadline, whichever a slow machine hits first
                check(f"tc.fetch.{label}_timed_out", "timeout" in r.out.get("miss-reason", "").lower(), r.out.get("miss-reason"))
            outs = open(r.gout).read() if os.path.exists(r.gout) else ""
            check(f"tc.fetch.{label}_redacted", "SECRETSIG" not in r.log + outs and "198.51.100.1/blob/1" in r.log if fault == "redirect_http"
                  else "SECRETSIG" not in r.log + outs, r.log[-600:])

    def pinned():
        # toolchain-sha256: the caller's reviewed digest is the only anchor: a match is a hit
        # without reading the release's .sha256; a mismatch is a miss before anything is
        # unpacked or run; an unusable value or no line for this platform is a miss before any
        # request at all.
        prev = rv("pinned")
        pkg = commit_pkg(prev, mode="orphan")  # its stand-in compiler would leave orphan.pid if run
        serve(prev, pkg, published=True)
        digest = hashlib.sha256(pkg).hexdigest()
        piddir = os.path.join(tmp, "pids-pinned")
        os.makedirs(piddir, exist_ok=True)

        def reqs(n0):
            return [p_ for m_, p_, _ in mock.requests[n0:] if prev in p_]

        good_rev, good_pkg = rv("pinned-good"), commit_pkg(rv("pinned-good"))
        serve(good_rev, good_pkg, published=True)
        lines = f"# reviewed with the pin\n{HOST_PLAT} {hashlib.sha256(good_pkg).hexdigest()}\ndarwin-arm64 {'1' * 64}\n"
        # Omitted (action.yml's default, or no variable at all outside the action): the release's .sha256.
        for label, extra in (("default", {"toolchain-sha256": "(not given)"}), ("absent", {})):
            n0 = len(mock.requests)
            d = os.path.join(tmp, f"case-pinned-omitted-{label}", "tc")
            f = fetch(tmp, dict({"pion-rev": good_rev, "toolchain-dir": d}, **extra), _URL=mock.url)
            got = [p_ for m_, p_, _ in mock.requests[n0:] if good_rev in p_]
            check(f"tc.pinned.omitted_{label}", f.out.get("toolchain-hit") == "true" and any(p_.endswith(".sha256") for p_ in got), (f.out, got))
        for label, spec in (("single", hashlib.sha256(good_pkg).hexdigest().upper()), ("lines", lines)):
            n0 = len(mock.requests)
            d = os.path.join(tmp, f"case-pinned-hit-{label}", "tc")
            f = fetch(tmp, {"pion-rev": good_rev, "toolchain-dir": d, "toolchain-sha256": spec}, _URL=mock.url)
            got = [p_ for m_, p_, _ in mock.requests[n0:] if good_rev in p_]
            check(f"tc.pinned.hit_{label}", f.out.get("toolchain-hit") == "true" and got and not any(p_.endswith(".sha256") for p_ in got), (f.out, got))
        n0 = len(mock.requests)
        m = miss("pinned_mismatch", {"pion-rev": prev, "toolchain-sha256": "0" * 64}, "toolchain-sha256 mismatch",
                 "::warning title=setup-pion: toolchain-sha256 mismatch::", SETUP_PION_TEST_PIDDIR=piddir)
        got = reqs(n0)
        check("tc.pinned.mismatch_not_unpacked_or_run", os.listdir(piddir) == [] and len(got) == 1 and not got[0].endswith(".sha256"), (os.listdir(piddir), got))
        want_shard = f"ci-toolchains-{prev[0]}"
        check(
            "tc.pinned.mismatch_distinguishes_sha256sums",
            want_shard in m.log
            and "SHA256SUMS" in m.log
            and "status --rev" in m.log
            and want_shard in m.out.get("miss-reason", "")
            and "SHA256SUMS" in m.out.get("miss-reason", ""),
            (m.log, m.out.get("miss-reason")),
        )
        for label, spec, want in (("no_line", f"darwin-arm64 {digest}", f"no line for {HOST_PLAT}"),
                                  ("malformed", f"{HOST_PLAT} {digest[:60]}", "is not `<platform> <sha256>`"),
                                  ("unknown_platform", f"solaris-sparc {digest}", "is not `<platform> <sha256>`"),
                                  ("conflict", f"{HOST_PLAT} {digest}\n{HOST_PLAT} {'2' * 64}", "two different digests"),
                                  # Given but blank (e.g. an unset `${{ env.X }}`): enforced, so unusable, not the old path.
                                  ("empty", "", "given but empty"), ("blank", " \t\n ", "given but empty")):
            n0 = len(mock.requests)
            miss(f"pinned_{label}", {"pion-rev": prev, "toolchain-sha256": spec}, want, "::warning title=setup-pion: toolchain-sha256 unusable::")
            check(f"tc.pinned.{label}_no_request", reqs(n0) == [], reqs(n0))

    if WIN_SUBSET:
        parallel(hit_then_no_reuse, identity)
    else:
        parallel(no_request_misses, hit_then_no_reuse, default_dirs, empty_dir_filled, tags, identity, store_faults, pinned)
    # Every fetch case has its own parent directory (case-*), where its staging directory lives:
    # a leftover names the case that left it.
    left = sorted(os.path.relpath(os.path.join(dp, n), tmp) for dp, dns, _ in os.walk(tmp) for n in dns if n.startswith(".pion-fetch-"))
    check("tc.fetch.no_staging_left", left == [], left)


def status_tests(tmp, mock):
    """`setup-pion-ci.py status`: complete = a well-formed checksum file and the archive answering,
    on all five platforms; anonymous, bounded, never fails."""
    def status(*args):
        return py_run([PY, SCRIPT, "status", "--repo-url", mock.url + "/o/r", "--api-url", mock.url + "/api", "--json", *args], timeout=60)

    plats = ("darwin-arm64", "linux-arm64", "linux-x86_64", "windows-arm64", "windows-x86_64")

    def name(r, p):
        return f"pion-{r}-{p}{'.zip' if p.startswith('windows') else '.tar.gz'}"

    full, sidecars_only, partial, malformed = "b0" * 20, "b3" * 20, "b1" * 20, "b4" * 20
    for p in plats:
        data = b"archive " + p.encode()
        mock.add_asset(mock.rel(full), name(full, p), data)  # published: GET and HEAD go through the 302
        mock.add_asset(mock.rel(full), name(full, p) + ".sha256", sha_line(data, name(full, p)))
        mock.extra[("ci-toolchains-b", name(sidecars_only, p) + ".sha256")] = sha_line(data, name(sidecars_only, p))
        mock.extra[("ci-toolchains-b", name(malformed, p))] = data
        mock.extra[("ci-toolchains-b", name(malformed, p) + ".sha256")] = b"x"
    mock.extra[("ci-toolchains-b", name(partial, "linux-x86_64"))] = b"a"
    mock.extra[("ci-toolchains-b", name(partial, "linux-x86_64") + ".sha256")] = sha_line(b"a", name(partial, "linux-x86_64"))
    n_req = len(mock.requests)
    r = status("--rev", partial.upper())
    doc = json.loads(r.stdout or "{}")
    row = (doc.get("rows") or [{}])[0]
    check("tc.status.rev", r.returncode == 0 and doc.get("ok") and row.get("platforms", {}).get("linux-x86_64") is True
          and row["platforms"]["darwin-arm64"] is False and row.get("complete") is False, r.stdout + r.stderr)
    check("tc.status.anonymous", all(not auth for _, _, auth in mock.requests[n_req:]), mock.requests[n_req:])
    # --rev gives each platform's archive digest (of the bytes, agreeing with its .sha256), ready to
    # paste next to a pin as setup-pion `toolchain-sha256`.
    n_store = len(mock.storage.methods)
    rj = json.loads(status("--rev", full).stdout or "{}")
    want = {p: hashlib.sha256(b"archive " + p.encode()).hexdigest() for p in plats}
    check("tc.status.rev_digests", (rj.get("rows") or [{}])[0].get("sha256") == want, rj)
    rt = py_run([PY, SCRIPT, "status", "--repo-url", mock.url + "/o/r", "--api-url", mock.url + "/api", "--rev", full], timeout=60)
    check("tc.status.rev_paste_block", "toolchain-sha256: |" in rt.stdout and all(f"  {p} {d}" in rt.stdout for p, d in want.items()), rt.stdout)
    # An archive that does not hash to its own .sha256 gets no digest to paste: a `#` line says why.
    bad = "b5" * 20
    for p in plats:
        data = b"archive " + p.encode()
        mock.add_asset(mock.rel(bad), name(bad, p), data + (b"!" if p == "linux-arm64" else b""))
        mock.add_asset(mock.rel(bad), name(bad, p) + ".sha256", sha_line(data, name(bad, p)))
    rj = json.loads(status("--rev", bad).stdout or "{}")
    row = (rj.get("rows") or [{}])[0]
    rt = py_run([PY, SCRIPT, "status", "--repo-url", mock.url + "/o/r", "--api-url", mock.url + "/api", "--rev", bad], timeout=60)
    check("tc.status.rev_digest_disagrees", row.get("sha256", {}).get("linux-arm64") is None
          and "its .sha256 says" in row.get("sha256_problems", {}).get("linux-arm64", "")
          and row["sha256"].get("linux-x86_64") == want["linux-x86_64"]
          and "# linux-arm64: no digest:" in rt.stdout and "  linux-arm64 " not in rt.stdout, (row, rt.stdout))
    # Every archive disagreeing: no digest to paste, the problems still printed, and the summary
    # says so (never a clean `complete`).
    allbad = "d7" * 20
    for p in plats:
        data = b"archive " + p.encode()
        mock.add_asset(mock.rel(allbad), name(allbad, p), data + b"!")
        mock.add_asset(mock.rel(allbad), name(allbad, p) + ".sha256", sha_line(data, name(allbad, p)))
    rj = json.loads(status("--rev", allbad).stdout or "{}")
    row = (rj.get("rows") or [{}])[0]
    rt = py_run([PY, SCRIPT, "status", "--repo-url", mock.url + "/o/r", "--api-url", mock.url + "/api", "--rev", allbad], timeout=60)
    check("tc.status.rev_all_digests_bad", row.get("sha256_verified") is False and len(row.get("sha256_problems", {})) == 5
          and "5 digest problem(s)" in rt.stdout and rt.stdout.count("# ") == 5 and "toolchain-sha256: |" not in rt.stdout, (row, rt.stdout))
    check("tc.status.rev_verified_flag", (json.loads(status("--rev", full).stdout or "{}").get("rows") or [{}])[0].get("sha256_verified") is True, "")
    del mock.storage.methods[n_store:]  # the digest downloads above; the list mode below only probes
    check("tc.status.archive_probed_not_downloaded", any(m_ == "HEAD" for m_, _, _ in mock.requests[n_req:]), mock.requests[n_req:])
    # A shard whose release was deleted while its tag remains, and one that never had a release:
    # each says why nothing is published, instead of looking like an ordinary "none".
    mock.orphan_tags.add("ci-toolchains-e")
    for rv_, want, state in (("e1" * 20, "release `ci-toolchains-e` is missing but its tag still exists", "no-release"),
                             ("a1" * 20, "release `ci-toolchains-a` does not exist", "none")):
        rj = json.loads(status("--rev", rv_).stdout or "{}")
        row_ = (rj.get("rows") or [{}])[0]
        rt = py_run([PY, SCRIPT, "status", "--repo-url", mock.url + "/o/r", "--api-url", mock.url + "/api", "--rev", rv_], timeout=60)
        check(f"tc.status.shard_{state}", want in row_.get("shard_problem", "") and row_.get("complete") is False
              and rt.stdout.split()[1:2] == [state] and want in rt.stdout, (rj, rt.stdout))
    rp = json.loads(status("--rev", partial).stdout or "{}")
    check("tc.status.partial_has_no_shard_problem", "shard_problem" not in ((rp.get("rows") or [{}])[0]), rp)
    # The list mode never asks about shards (an all-missing commit is common there, and the
    # anonymous API quota is 60 an hour per shared runner IP).
    mock.commits = ["e1" * 20, "a1" * 20]
    n_req = len(mock.requests)
    rl = json.loads(status().stdout or "{}")
    shard_reqs = [p_ for m_, p_, _ in mock.requests[n_req:] if "/releases/tags/" in p_ or "/git/ref/" in p_]
    check("tc.status.list_mode_no_shard_queries", rl.get("ok") and shard_reqs == [] and all("shard_problem" not in r for r in rl.get("rows", [])), (shard_reqs, rl))
    mock.commits = [partial, sidecars_only, malformed, full, "b2" * 20]
    r = status()
    doc = json.loads(r.stdout or "{}")
    rows = {x["rev"]: x for x in doc.get("rows", [])}
    check("tc.status.newest_complete", r.returncode == 0 and doc.get("complete") == [full] and len(rows) == 5, r.stdout + r.stderr)
    check("tc.status.sidecar_without_archive_not_complete", rows.get(sidecars_only, {}).get("complete") is False, rows.get(sidecars_only))
    check("tc.status.malformed_sidecar_not_complete", rows.get(malformed, {}).get("complete") is False, rows.get(malformed))
    # The probes of published archives follow the 302 with HEAD (Python < 3.13 would turn it into
    # a GET of the whole archive): the object store saw no GET from status.
    names = {str(a["id"]): n for rel in mock.releases.values() for n, a in rel["assets"].items()}
    probes = [(m_, names.get(aid, aid)) for m_, aid in mock.storage.methods if not names.get(aid, "").endswith(".sha256")]
    check("tc.status.head_kept_across_redirect", probes and all(m_ == "HEAD" for m_, _ in probes), probes)
    # A broken HTTP answer to the archive probe is `unknown`, never a crash (status never fails);
    # one platform failing to answer while the other four are known missing is `false`, not unknown.
    garbled, one_error = "b5" * 20, "b6" * 20
    for p in plats:
        data = b"archive " + p.encode()
        mock.extra[("ci-toolchains-b", name(garbled, p))] = data
        mock.extra[("ci-toolchains-b", name(garbled, p) + ".sha256")] = sha_line(data, name(garbled, p))
        mock.faults[name(garbled, p)] = "garbage"
    mock.extra[("ci-toolchains-b", name(one_error, "linux-x86_64") + ".sha256")] = b"x"
    mock.faults[name(one_error, "linux-x86_64") + ".sha256"] = "500"
    rg = status("--rev", garbled)
    dg_ = json.loads(rg.stdout or "{}")
    rowg = (dg_.get("rows") or [{}])[0]
    check("tc.status.bad_http_answer_unknown", rg.returncode == 0 and "Traceback" not in rg.stderr and rowg.get("complete") is None
          and all(v is None for v in rowg.get("platforms", {}).values()), rg.stdout + rg.stderr[-600:])
    # The HEAD probe of the archive obeys the same URL policy: a redirect to plain HTTP is refused
    # (unknown), never followed.
    downgraded = "b7" * 20
    for p in plats:
        data = b"archive " + p.encode()
        mock.extra[("ci-toolchains-b", name(downgraded, p))] = data
        mock.extra[("ci-toolchains-b", name(downgraded, p) + ".sha256")] = sha_line(data, name(downgraded, p))
        mock.faults[name(downgraded, p)] = "redirect_http"
    t0 = time.time()
    rd = status("--rev", downgraded, "--timeout-s", "15")
    dt = time.time() - t0
    rowd = (json.loads(rd.stdout or "{}").get("rows") or [{}])[0]
    # Refused at the hop: answers at once (following it would wait on 198.51.100.1, a TEST-NET
    # address nothing answers, until the probe's 10 s timeout).
    check("tc.status.head_downgrade_refused", rd.returncode == 0 and rowd.get("complete") is None and dt < 7
          and all(v is None for v in rowd.get("platforms", {}).values()), (round(dt, 1), rd.stdout + rd.stderr[-600:]))
    re_ = status("--rev", one_error)
    rowe = (json.loads(re_.stdout or "{}").get("rows") or [{}])[0]
    check("tc.status.known_missing_beats_unknown", re_.returncode == 0 and rowe.get("platforms", {}).get("linux-x86_64") is None
          and rowe.get("complete") is False, re_.stdout + re_.stderr[-600:])
    dead = http.server.HTTPServer(("127.0.0.1", 0), http.server.BaseHTTPRequestHandler)
    port = dead.server_address[1]
    dead.server_close()
    r = py_run([PY, SCRIPT, "status", "--api-url", f"http://127.0.0.1:{port}", "--timeout-s", "2", "--json"], timeout=30)
    check("tc.status.fail_open", r.returncode == 0 and json.loads(r.stdout or "{}").get("ok") is False, r.stdout + r.stderr)
def finish():
    if FAILS:
        for f in FAILS:
            print(f"FAIL: {f}", file=sys.stderr)
        print(f"test-setup-pion-ci: {len(FAILS)} failed, {PASSED} passed", file=sys.stderr)
        sys.exit(1)
    print(f"PASS: test-setup-pion-ci.sh ({PASSED} checks, {'windows' if WIN else sys.platform}{', ' + ONLY + ' only' if ONLY else ''}{', real pionc' if REAL_PIONC else ''})")
    sys.exit(0)


# What the toolchain section tests: a change to any of these runs it in CI (toolchain_gate).
# Conservative on purpose: when unsure whether a file matters, it is listed. Directories end in /.
TOOLCHAIN_INPUTS = (
    ".github/actions/setup-pion/",
    "scripts/ci-toolchain.py",
    "scripts/ci-stage-result.py",
    "scripts/package-release.sh",   # the per-commit archive layout
    "scripts/build-release.sh",     # the --release step ci-toolchain.py mirrors
    "scripts/build-pionc-release.sh",  # the one official --release build `stage` runs
    "scripts/test-setup-pion-ci.sh",
    "docs/ci-template.md",          # the time budget it quotes is checked against the constants
)
# Inputs of the full section only, not of its Windows subset (PION_SETUP_TEST_ONLY=
# toolchain-windows, test-windows.sh), each with why: a change to only these runs the section
# in the Linux lint step and leaves the Windows subset skipped.
TOOLCHAIN_WINDOWS_SKIPS = {
    "docs/ci-template.md": "read only by tc.budget.docs_quote_the_constants (publisher_run_tests), "
                           "which the Windows subset returns before; the constants it quotes are platform-neutral",
}
# Repository files the toolchain code names that cannot change what the toolchain section tests
# (each with why). Everything else it names must be in TOOLCHAIN_INPUTS (toolchain_inputs_complete).
_CALLER = "a caller, named only in comments and usage text; the section never reads it, and running the section cannot catch a caller that stops calling it"
TOOLCHAIN_NOT_INPUTS = {
    "compiler/src/cli/main.pion": "named in a comment as where TOOLCHAIN_TARGETS' names come from; the section runs stand-in compilers",
    ".github/workflows/ci.yml": _CALLER,
    "scripts/test-windows.sh": _CALLER,
    "scripts/test-linux.sh": _CALLER,
    "scripts/verify-all.sh": _CALLER,
}
# The code whose references toolchain_inputs_complete reads.
TOOLCHAIN_CODE = (
    ".github/actions/setup-pion/setup-pion-ci.py",
    ".github/actions/setup-pion/action.yml",
    "scripts/ci-toolchain.py",
    "scripts/ci-stage-result.py",
    "scripts/test-setup-pion-ci.sh",
)
REPO = os.path.dirname(os.path.dirname(PUBLISHER))


def toolchain_relevant(path, windows=False):
    """Whether a change to `path` runs the section (`windows`: its Windows subset)."""
    if windows and path in TOOLCHAIN_WINDOWS_SKIPS:
        return False
    return any(path.startswith(x) if x.endswith("/") else path == x for x in TOOLCHAIN_INPUTS)


def toolchain_inputs_complete():
    """Every repository file the toolchain code refers to (a path literal such as
    `scripts/x.sh`, or os.path.join(ROOT, "a", "b")) is a TOOLCHAIN_INPUT or a listed
    TOOLCHAIN_NOT_INPUT: a new dependency outside the set fails here, so the gate below cannot
    silently skip a run that it should make. Directories (build arguments such as
    compiler/src/core) are not files the section reads."""
    lit = re.compile(r"(?<![\w./-])((?:\.github|scripts|runtime|compiler|std|tests|bootstrap|docs|tools|lean|vendor)/[\w./-]*\w)")
    join = re.compile(r"""os\.path\.join\(\s*(?:ROOT|REPO)\s*,((?:\s*(?:"[^"]+"|'[^']+')\s*,?)+)\)""")
    missing = []
    for code in TOOLCHAIN_CODE:
        with open(os.path.join(REPO, code), encoding="utf-8") as f:
            text = f.read()
        refs = set(lit.findall(text))
        for m in join.finditer(text):
            refs.add("/".join(a or b for a, b in re.findall(r""""([^"]+)"|'([^']+)'""", m.group(1))))
        for ref in sorted(refs):
            if os.path.isfile(os.path.join(REPO, ref)) and not toolchain_relevant(ref) and ref not in TOOLCHAIN_NOT_INPUTS:
                missing.append(f"{code} -> {ref}")
    return missing


def toolchain_gate(repo=None, env=None, windows=False):
    """(run, why): in GitHub Actions, whether a TOOLCHAIN_INPUT changed since the base (pull
    request: its base commit; merge queue: merge_group.base_sha; push: `before`); outside it, or
    whenever the base or the diff cannot be had (each git call is cut at 8 s), run.
    Known edge: a main push whose run was superseded in the concurrency group is not covered by
    the next push's gate (its base is `before`); such changes ran this section in their own pull
    request, and under a merge queue the edge goes away."""
    repo = repo or REPO
    env = os.environ if env is None else env
    if env.get("PION_SETUP_TEST_GATE_DELAY_S"):  # this test script's own hook (tc.gate.not_in_deadline)
        time.sleep(float(env["PION_SETUP_TEST_GATE_DELAY_S"]))
    ev, payload_path = env.get("GITHUB_EVENT_NAME", ""), env.get("GITHUB_EVENT_PATH", "")
    if not ev or not payload_path:
        return True, "not a GitHub Actions run"
    try:
        with open(payload_path, encoding="utf-8") as f:
            payload = json.load(f)
        base = (payload.get("pull_request") or {}).get("base", {}).get("sha", "") if ev == "pull_request" else \
            (payload.get("merge_group") or {}).get("base_sha", "") if ev == "merge_group" else \
            payload.get("before", "") if ev == "push" else ""
    except (OSError, ValueError, AttributeError) as e:
        return True, f"cannot read the event payload ({e})"
    if not re.fullmatch(r"[0-9a-f]{40}", base or "") or set(base) == {"0"}:
        return True, f"no base commit for event {ev}"
    git = shutil.which("git")
    if not git and WIN:  # the Windows job has Git for Windows, not always on PATH
        for cand in (r"C:\Program Files\Git\cmd\git.exe", r"C:\Program Files\Git\bin\git.exe"):
            if os.path.isfile(cand):
                git = cand
                break
    if not git:
        return True, "no git to compare with the base"

    # Never wait on a credential prompt (a 401 or an odd answer from the remote): no stdin, no
    # terminal prompt, no credential-manager dialog.
    genv = dict(os.environ, GIT_TERMINAL_PROMPT="0", GCM_INTERACTIVE="never")

    def g(*args, timeout=8, text=True):
        return subprocess.run([git, "-C", repo, *args], capture_output=True, text=text, timeout=timeout,
                              stdin=subprocess.DEVNULL, env=genv)

    try:
        if g("cat-file", "-e", base + "^{commit}").returncode != 0:
            # Names only: no blobs (the base tree holds a 7.5 MB seed), and a short cap.
            g("fetch", "--no-tags", "--quiet", "--depth=1", "--filter=blob:none", "origin", base, timeout=8)
        # --no-renames: names only, both sides of a rename (a moved input is a change to it),
        # and no rename detection, which in this blob-less partial clone would fetch blobs one
        # by one for every added/deleted pair. -z: names exactly as stored (no quoting of
        # special or non-ASCII characters, no line splitting of a name holding a newline).
        r = g("diff", "--no-renames", "--name-only", "-z", base, "HEAD", text=False)
    except (OSError, subprocess.SubprocessError) as e:
        return True, f"cannot diff against {base[:12]} ({e})"
    if r.returncode != 0:
        return True, f"cannot diff against {base[:12]}: {os.fsdecode(r.stderr).strip()[:200]}"
    hit = [n for n in (os.fsdecode(x) for x in r.stdout.split(b"\0") if x) if toolchain_relevant(n, windows)]
    if hit:
        return True, f"{len(hit)} toolchain-related change(s) since {base[:12]}: {', '.join(hit[:5])}"
    return False, f"no toolchain-related change since {base[:12]}"


# PION_SETUP_TEST_ONLY=toolchain: only the per-commit toolchain section (what the Windows CI job runs).
ONLY = os.environ.get("PION_SETUP_TEST_ONLY", "")
if ONLY not in ("", "toolchain", "toolchain-windows", "host"):
    print(f"error: PION_SETUP_TEST_ONLY must be empty, toolchain, toolchain-windows or host, got {ONLY!r}", file=sys.stderr)
    sys.exit(2)
WIN_SUBSET = ONLY == "toolchain-windows"
_deadline = os.environ.get("PION_SETUP_TEST_DEADLINE_S", "")


def start_deadline():
    """A hard limit of its own: past it, report what failed or never finished and exit 1 (inside a
    CI job with a hard cap, a failure with a log beats the whole job being cancelled). Started
    only once the tests themselves start: the toolchain gate's own git calls are not counted."""
    if not _deadline:
        return
    print(f"[deadline] {float(_deadline):g}s from now", flush=True)

    def _expire(limit=float(_deadline)):
        time.sleep(limit)
        with CHECK_LOCK:
            for f in FAILS:
                print(f"FAIL: {f}", file=sys.stderr)
            print(f"FAIL: test-setup-pion-ci.sh exceeded PION_SETUP_TEST_DEADLINE_S={limit:g}s "
                  f"({PASSED} checks passed, groups done: {', '.join(GROUP_TIMES) or 'none'})", file=sys.stderr, flush=True)
            sys.stdout.flush()
            _stop_fork_server()
            os._exit(1)

    threading.Thread(target=_expire, daemon=True).start()


if ONLY in ("toolchain", "toolchain-windows"):
    t_start = time.time()
    gap = toolchain_inputs_complete()
    check("tc.inputs_complete", gap == [], "not in TOOLCHAIN_INPUTS (add them, or to TOOLCHAIN_NOT_INPUTS with why): " + "; ".join(gap))
    check("tc.windows_skips_are_inputs", all(toolchain_relevant(x) for x in TOOLCHAIN_WINDOWS_SKIPS), sorted(TOOLCHAIN_WINDOWS_SKIPS))
    run, why = toolchain_gate(windows=WIN_SUBSET)
    if not run:
        print(f"skipped: {why} (toolchain section, PION_SETUP_TEST_ONLY={ONLY})")
        finish()
    print(f"running the toolchain section: {why}")
    start_deadline()
    with tempfile.TemporaryDirectory(prefix="setup-pion-ci-test-") as tmp:
        toolchain_tests(tmp)
    print(f"[TIME] toolchain section: {time.time() - t_start:.1f}s ({', '.join(GROUP_TIMES)})")
    for sec, name in sorted(CASE_TIMES, reverse=True)[:12]:
        print(f"[CASE_TIME] {name}: {sec:.1f}s")
    finish()

def logic_sections(tmp, ws, old_pionc, rt, empty_path):
    """Sections 1-12: the restore / save logic against mock compilers (pure Python and
    environment-simulated runners: the same on every host, so CI runs them on Linux only)."""
    def make_ws(name):
        w = os.path.join(tmp, name)
        write(os.path.join(w, "pion.lock"), b"lock-v1\n")
        write(os.path.join(w, "pkgs", "a", "pion.lock"), b"lock-a\n")
        return w

    def sec_1_to_5():
        ws1 = make_ws("ws-1to5")
        rt1 = os.path.join(tmp, "tc-1to5", "lib", "libpionrt.a")
        write(rt1, b"rt-v1")
        old1 = mock_pionc(os.path.join(tmp, "tc-1to5", "bin"))
        # 1. Built-in fallback keys (old pionc without `cache key`), decoupled PION_GIT_CACHE_DIR
        r1 = restore(tmp, ws1, {"pionc": old1, "cc": "none"}, PION_CACHE_DIR=os.path.join(tmp, "custom-cas"))
        check("fallback.rc", r1.proc.returncode == 0, r1.log)
        o = r1.out
        check("fallback.source", o.get("key-source") == "builtin", o)
        check("fallback.cas_prefix", o.get("cas-restore-prefix", "").startswith("pion-cas-linux-linux-x64-"), o)
        check("fallback.cc_none", o.get("cas-restore-prefix", "").endswith("-cc-none-"), o)
        check("fallback.lock_prefix_extends_prefix", o.get("cas-lock-prefix", "").startswith(o.get("cas-restore-prefix", "?")), o)
        check("fallback.cas_key_day_bucket", o.get("cas-key") == o.get("cas-lock-prefix", "?") + DAY, o)
        check("fallback.git_key", o.get("git-key", "").startswith("pion-git-linux-x64-") and o.get("git-key", "").startswith(o.get("git-restore-prefix", "?")), o)
        check("fallback.cas_dir_from_env", o.get("cas-dir") == os.path.join(tmp, "custom-cas"), o)
        ge = r1.genv_kv
        check("fallback.exports_cache_dir", ge.get("PION_CACHE_DIR") == os.path.join(tmp, "custom-cas"), ge)
        gdir = ge.get("PION_GIT_CACHE_DIR", "")
        check("fallback.exports_git_dir", gdir and not gdir.startswith(ge.get("PION_CACHE_DIR", "") + os.sep), ge)
        check("fallback.git_dir_exists", os.path.isdir(gdir), gdir)
        check("fallback.locks", ge.get("PION_SETUP_LOCKS") == "pion.lock,pkgs/a/pion.lock", ge)
        check("fallback.save_handoff", all(ge.get(k) for k in ("PION_SETUP_CAS_KEY", "PION_SETUP_GIT_KEY", "PION_SETUP_CAS_DIR", "PION_SETUP_GIT_DIR")), ge)
        check("fallback.start_epoch_fallback", ge.get("PION_SETUP_START_EPOCH", "").isdigit(), ge)
        r1b = restore(tmp, ws1, {"pionc": old1, "cc": "none"}, JOB_START_EPOCH="1234")
        check("restore.no_start_fallback_with_epoch", "PION_SETUP_START_EPOCH" not in r1b.genv_kv, r1b.genv_kv)
        r1c = restore(tmp, ws1, {"pionc": old1, "cc": "none"}, PION_SETUP_UTC_DAY="2026-12-11")
        check("daybucket.new_day_new_key", r1c.out.get("cas-key") != o.get("cas-key") and r1c.out.get("cas-lock-prefix") == o.get("cas-lock-prefix"), (r1c.out, o))
        check("daybucket.git_key_same", r1c.out.get("git-key") == o.get("git-key"), r1c.out)

        # 2. ImageVersion rotation never changes the keys (macOS too, cc_abi from cc --version)
        keys = []
        for iv in ("20261201.1", "20261208.4"):
            r = restore(tmp, ws1, {"pionc": old1}, ImageVersion=iv, RUNNER_OS="macOS", RUNNER_ARCH="ARM64")
            check(f"imagever.rc.{iv}", r.proc.returncode == 0, r.log)
            keys.append((r.out.get("cas-key"), r.out.get("git-key")))
            check(f"imagever.no_image_in_key.{iv}", iv not in r.out.get("cas-key", ""), r.out)
        check("imagever.invariant", keys[0] == keys[1] and keys[0][0], keys)
        check("imagever.macos_arch", (keys[0][0] or "").startswith("pion-cas-linux-darwin-arm64-"), keys)

        # 3. libpionrt.a change invalidates the CAS prefix, not the git key
        write(rt1, b"rt-v2")
        r3 = restore(tmp, ws1, {"pionc": old1, "cc": "none"})
        check("rtlib.cas_prefix_changes", r3.out.get("cas-restore-prefix") != o.get("cas-restore-prefix"), (r3.out, o))
        check("rtlib.git_key_same", r3.out.get("git-key") == o.get("git-key"), (r3.out, o))
        write(rt1, b"rt-v1")

        # 3b. libpionrt_simd.a is hashed when present, optional for older toolchains,
        # and PION_RT_SIMD_LIB=0 omits it from pion_id.
        simd1 = os.path.join(tmp, "tc-1to5", "lib", "libpionrt_simd.a")
        write(simd1, b"simd-v1")
        r3s1 = restore(tmp, ws1, {"pionc": old1, "cc": "none"})
        check("simdlib.present_changes_prefix", r3s1.out.get("cas-restore-prefix") != o.get("cas-restore-prefix"), (r3s1.out, o))
        check("simdlib.git_key_same", r3s1.out.get("git-key") == o.get("git-key"), (r3s1.out, o))
        write(simd1, b"simd-v2")
        r3s2 = restore(tmp, ws1, {"pionc": old1, "cc": "none"})
        check("simdlib.change_invalidates_cas_prefix", r3s2.out.get("cas-restore-prefix") != r3s1.out.get("cas-restore-prefix"), (r3s2.out, r3s1.out))
        check("simdlib.change_git_key_same", r3s2.out.get("git-key") == o.get("git-key"), (r3s2.out, o))
        r3s0 = restore(tmp, ws1, {"pionc": old1, "cc": "none"}, PION_RT_SIMD_LIB="0")
        check("simdlib.disabled_matches_absent", r3s0.out.get("cas-restore-prefix") == o.get("cas-restore-prefix"), (r3s0.out, o))
        os.unlink(simd1)

        # 4. Lock change: same CAS restore prefix (warm CAS), new lock prefix, CAS and git keys
        write(os.path.join(ws1, "pion.lock"), b"lock-v2\n")
        r4 = restore(tmp, ws1, {"pionc": old1, "cc": "none"})
        check("locks.prefix_same", r4.out.get("cas-restore-prefix") == o.get("cas-restore-prefix"), (r4.out, o))
        check("locks.lock_prefix_changes", r4.out.get("cas-lock-prefix") != o.get("cas-lock-prefix"), (r4.out, o))
        check("locks.git_key_changes", r4.out.get("git-key") != o.get("git-key"), (r4.out, o))
        write(os.path.join(ws1, "pion.lock"), b"lock-v1\n")

        # 5. Explicit pion-id, missing pionc, same dirs
        r5 = restore(tmp, ws1, {"pion-id": "abc123/rev", "cc": "none"}, PATH=empty_path)
        check("pionid.rc", r5.proc.returncode == 0, r5.log)
        check("pionid.used", "-abc123-rev-" in r5.out.get("cas-key", ""), r5.out)
        r5b = restore(tmp, ws1, {"cc": "none"}, PATH=empty_path)
        check("nopionc.fail_closed", r5b.proc.returncode == 1 and "no `pionc`" in r5b.log, r5b.log)
        r5c = restore(tmp, ws1, {"pionc": old1, "cas-dir": os.path.join(tmp, "same"), "git-dir": os.path.join(tmp, "same")})
        check("samedir.fail_closed", r5c.proc.returncode == 1, r5c.log)

    key_doc = {
        "ok": True, "prefix": "pion-cas", "slot": "linux", "os_arch": "linux-x64", "pion_id": "p1",
        "cc_abi": "c1", "locks_hash": "l1", "key": "pion-cas-linux-linux-x64-p1-c1-l1",
        "restore_prefix": "pion-cas-linux-linux-x64-p1-c1-",
    }

    def refresh_tests():
        with open(os.path.join(os.path.dirname(SCRIPT), "action.yml"), encoding="utf-8") as f:
            action = f.read()
        inputs = action.partition("\ninputs:\n")[2].partition("\noutputs:")[0]
        step = action.partition("    - name: Compute Pion cache keys\n")[2].partition("\n    - name:")[0]
        env_lines = step.partition("      env:\n")[2].partition("      run:")[0].splitlines()
        save_step = action.partition("    - name: Plan and pack Pion cache save\n")[2].partition("\n    - name:")[0]
        save_env_lines = save_step.partition("      env:\n")[2].partition("      run:")[0].splitlines()
        for in_name, env_var, eff_default in (
            ("prefix", "PION_SETUP_IN_PREFIX", "pion"),
            ("refresh-hours", "PION_SETUP_IN_REFRESH_HOURS", "24"),
            ("locks", "PION_SETUP_IN_LOCKS", "**/pion.lock"),
        ):
            blk = re.split(r"\n  (?=\S)", inputs.partition(f"\n  {in_name}:\n")[2], maxsplit=1)[0]
            check(f"inherit.action.default.{in_name}", re.match(r'(?:    .*\n)*?    default: ""\n', blk + "\n"), blk)
            check(f"inherit.action.desc.{in_name}", eff_default in blk and "inherits" in blk, blk)
            check(f"inherit.action.restore_env.{in_name}", f"        {env_var}: ${{{{ inputs.{in_name} }}}}" in env_lines)
            check(f"inherit.action.save_env.{in_name}", f"        {env_var}: ${{{{ inputs.{in_name} }}}}" in save_env_lines)
        refresh = inputs.partition("\n  refresh-hours:\n")[2]
        check("refresh.action.default", re.match(r'(?:    .*\n)*?    default: ""\n', refresh))
        check("refresh.action.env", "        PION_SETUP_IN_REFRESH_HOURS: ${{ inputs.refresh-hours }}" in env_lines)

        midnight = 1796860800  # 2026-12-10 00:00:00 UTC
        no_locks = tempfile.mkdtemp(dir=tmp)
        new = mock_pionc(os.path.join(tmp, "tc-refresh"), key=json.dumps(key_doc))
        builtin = {"pionc": old_pionc, "cc": "none"}

        def at(inputs, seconds, hours=None, day=""):
            if hours is not None:
                inputs = dict(inputs, **{"refresh-hours": hours})
            return restore(tmp, no_locks, inputs, PION_SETUP_UTC_DAY=day, PION_SETUP_NOW=str(midnight + seconds))

        for source, inputs in (("builtin", builtin), ("pionc", {"pionc": new})):
            daily = at(inputs, 0).out
            prefix = daily.get("cas-lock-prefix", "")
            check(f"refresh.{source}.daily", prefix and daily.get("cas-key") == prefix + DAY, daily)
            for hours, seconds, suffix in (
                ("24", 86399, ""), ("4", 14399, "-h00"), ("4", 14400, "-h04"),
                ("4", 28799, "-h04"), ("4", 28800, "-h08"), ("4", 86399, "-h20"),
                ("1", 14399, "-h03"), ("1", 14400, "-h04"), ("1", 86399, "-h23"),
            ):
                r = at(inputs, seconds, hours)
                check(f"refresh.{source}.{hours}.{seconds}",
                      r.proc.returncode == 0 and r.out.get("key-source") == source
                      and r.out.get("cas-key") == prefix + DAY + suffix
                      and all(r.out.get(k) == daily[k] for k in
                              ("cas-lock-prefix", "cas-restore-prefix", "git-key", "git-restore-prefix")),
                      (r.out, r.log))
            override = at(inputs, 14400, "4", "2026-12-11")
            check(f"refresh.{source}.override", override.out.get("cas-key") == prefix + "2026-12-11-h04", override.out)

        for bad in ("0", "5", "25", "-4", "abc", "\uff14"):
            r = at(builtin, 0, bad)
            check(f"refresh.invalid.{bad}", r.proc.returncode == 1 and "Traceback" not in r.log
                  and "::error title=setup-pion::refresh-hours must divide 24" in r.log, r.log)
        for bad in ("abc", "\uff14", "99999999999999999999"):
            r = restore(tmp, no_locks, builtin, PION_SETUP_NOW=bad)
            check(f"refresh.invalid.now.{bad}", r.proc.returncode == 1 and "Traceback" not in r.log
                  and "::error title=setup-pion::PION_SETUP_NOW" in r.log, r.log)

        # Start a fresh interpreter so PYTHONIOENCODING applies even on the POSIX fork server.
        base_env = at(builtin, 0).env
        for var, value, message in (
            ("PION_SETUP_IN_REFRESH_HOURS", "\uff14", "refresh-hours must divide 24"),
            ("PION_SETUP_NOW", "\uff14", "PION_SETUP_NOW must be a Unix timestamp"),
            ("PION_SETUP_IN_PIONC", "\uff14/missing-pionc", "pionc"),
        ):
            env = dict(base_env, PYTHONIOENCODING="cp1252:strict", PYTHONUTF8="0")
            env[var] = value
            proc = subprocess.run([PY, SCRIPT, "restore"], cwd=no_locks, env=env, capture_output=True,
                                  encoding="cp1252", errors="strict", timeout=90)
            log = proc.stdout + proc.stderr
            check(f"refresh.cp1252.{var}", proc.returncode == 1 and "Traceback" not in log
                  and f"::error title=setup-pion::{message}" in proc.stdout and r"\uff14" in proc.stdout, log)

        previous = at(builtin, 14399, "4").out["cas-key"]
        current = at(builtin, 14400, "4")
        key = current.out["cas-key"]
        check("refresh.warm", previous != key and previous.startswith(current.out["cas-lock-prefix"]), current.out)
        write(os.path.join(current.out["cas-dir"], "ssa/unit.ssa"))
        for hit, expected in (("false", "true"), ("true", "false")):
            hits = Run(tmp, "record-hits", {"PION_SETUP_CAS_HIT_RAW": hit, "PION_SETUP_GIT_HIT_RAW": "true"})
            env = save_env(current, JOB_START_EPOCH=str(midnight + 14400), PION_SETUP_NOW=str(midnight + 14460))
            env.update(hits.genv_kv)
            saved = Run(tmp, "save", env)
            check(f"refresh.save.hit_{hit}", saved.proc.returncode == 0 and saved.out.get("save-cas") == expected
                  and saved.out.get("cas-key") == key, (saved.out, saved.log))
        check("refresh.restore_env_exported", current.genv_kv.get("PION_SETUP_REFRESH_HOURS") == "4", current.genv_kv)

        # Save with pion-id inherits refresh-hours, prefix and locks from restore (including empty lock set),
        # and still allows explicit overrides.
        rev_inh = "3" * 40
        inh_ws = tempfile.mkdtemp(dir=tmp, prefix="inh-ws-")
        write(os.path.join(inh_ws, "pion.lock"), b"root-lock\n")
        write(os.path.join(inh_ws, "alt", "custom.lock"), b"alt-lock\n")
        for label, lock_in in (("custom_lock", "alt/custom.lock"), ("no_locks", "none")):
            inh_cas = os.path.join(tmp, f"inh-cas-{label}")
            inh_git = os.path.join(tmp, f"inh-git-{label}")
            write(os.path.join(inh_cas, "ssa/unit.ssa"))
            r_inh = restore(
                tmp, inh_ws,
                {
                    "pion-id": rev_inh,
                    "slot": "linux",
                    "cc": "none",
                    "prefix": "custom",
                    "refresh-hours": "6",
                    "locks": lock_in,
                    "cas-dir": inh_cas,
                    "git-dir": inh_git,
                },
                PION_SETUP_UTC_DAY="",
                PION_SETUP_NOW=str(midnight + 14400),
            )
            check(
                f"inherit.restore.{label}",
                r_inh.proc.returncode == 0
                and r_inh.genv_kv.get("PION_SETUP_REFRESH_HOURS") == "6"
                and r_inh.genv_kv.get("PION_SETUP_PREFIX") == "custom"
                and r_inh.out.get("cas-key", "").startswith("custom-cas-linux-")
                and r_inh.out.get("cas-key", "").endswith(f"-{DAY}-h00"),
                (r_inh.out, r_inh.genv_kv, r_inh.log),
            )
            want_locks = "alt/custom.lock" if lock_in != "none" else ""
            check(f"inherit.restore_locks.{label}", r_inh.genv_kv.get("PION_SETUP_LOCKS") == want_locks, r_inh.genv_kv)
            for hit, expected in (("true", "false"), ("false", "true")):
                s_inh = Run(
                    tmp, "save",
                    save_env(
                        r_inh,
                        _CWD=inh_ws,
                        PION_SETUP_CAS_HIT=hit,
                        PION_SETUP_GIT_HIT="true",
                        PION_SETUP_UTC_DAY="",
                        JOB_START_EPOCH=str(midnight + 14400),
                        PION_SETUP_NOW=str(midnight + 14460),
                    ),
                    {"pion-id": rev_inh},
                )
                check(
                    f"inherit.save.{label}.hit_{hit}",
                    s_inh.proc.returncode == 0
                    and s_inh.out.get("save-cas") == expected
                    and s_inh.out.get("cas-key") == r_inh.out.get("cas-key")
                    and s_inh.out.get("git-key") == r_inh.out.get("git-key"),
                    (s_inh.out, r_inh.out, s_inh.log),
                )
            # Explicit override on save wins over inherited refresh-hours (04:00 UTC: 6h -> -h00, 4h -> -h04).
            s_ov = Run(
                tmp, "save",
                save_env(
                    r_inh,
                    _CWD=inh_ws,
                    PION_SETUP_CAS_HIT="true",
                    PION_SETUP_GIT_HIT="true",
                    PION_SETUP_UTC_DAY="",
                    JOB_START_EPOCH=str(midnight + 14400),
                    PION_SETUP_NOW=str(midnight + 14460),
                ),
                {"pion-id": rev_inh, "refresh-hours": "4"},
            )
            check(
                f"inherit.save_override_refresh.{label}",
                s_ov.proc.returncode == 0
                and s_ov.out.get("save-cas") == "true"
                and s_ov.out.get("cas-key", "").endswith(f"-{DAY}-h04")
                and s_ov.out.get("cas-key", "").startswith("custom-cas-linux-")
                and s_ov.out.get("git-key") == r_inh.out.get("git-key"),
                (s_ov.out, r_inh.out, s_ov.log),
            )
            # Invalid inherited PION_SETUP_REFRESH_HOURS fails cleanly instead of silently defaulting to 24.
            s_bad_inh = Run(
                tmp, "save",
                save_env(
                    r_inh,
                    _CWD=inh_ws,
                    PION_SETUP_REFRESH_HOURS="5",
                    PION_SETUP_UTC_DAY="",
                    JOB_START_EPOCH=str(midnight + 14400),
                    PION_SETUP_NOW=str(midnight + 14460),
                ),
                {"pion-id": rev_inh},
            )
            check(
                f"inherit.invalid_env_refresh.{label}",
                s_bad_inh.proc.returncode == 1
                and "Traceback" not in s_bad_inh.log
                and "::error title=setup-pion::refresh-hours must divide 24" in s_bad_inh.log,
                s_bad_inh.log,
            )

    def sec_6():
        ws6 = make_ws("ws-6")
        # 6. Delegation to `pionc cache key --json` (pillar-1 contract)
        new_log = os.path.join(tmp, "new-pionc.log")
        new_pionc = mock_pionc(os.path.join(tmp, "tc-new"), key=json.dumps(key_doc), log=new_log)
        r6 = restore(tmp, ws6, {"pionc": new_pionc, "slot": "linux"})
        check("delegate.rc", r6.proc.returncode == 0, r6.log)
        check("delegate.source", r6.out.get("key-source") == "pionc", r6.out)
        check("delegate.cas_key", r6.out.get("cas-key") == f"pion-cas-linux-linux-x64-p1-c1-l1-{DAY}", r6.out)
        check("delegate.lock_prefix", r6.out.get("cas-lock-prefix") == "pion-cas-linux-linux-x64-p1-c1-l1-", r6.out)
        check("delegate.restore_prefix", r6.out.get("cas-restore-prefix") == "pion-cas-linux-linux-x64-p1-c1-", r6.out)
        check("delegate.git_keys", r6.out.get("git-key") == "pion-git-linux-x64-l1" and r6.out.get("git-restore-prefix") == "pion-git-linux-x64-", r6.out)
        calls = logged(new_log)
        check(
            "delegate.argv",
            calls and calls[-1]["argv"] == ["cache", "key", "--slot", "linux", "--prefix", "pion-cas", "--locks", "pion.lock,pkgs/a/pion.lock", "--json"],
            calls,
        )
        r6c = restore(tmp, ws6, {"pionc": new_pionc, "slot": "linux", "cc": "clang", "rt-lib": rt})
        calls = logged(new_log)
        check("delegate.explicit_cc", calls[-1]["argv"][-3:] == ["--cc", "clang", "--json"], calls[-1])
        check("delegate.rt_lib_env", calls[-1]["PION_RT_LIB"] == os.path.abspath(rt), calls[-1])
        n_before = len(logged(new_log))
        r6d = restore(tmp, ws6, {"pionc": new_pionc, "pion-id": "rev1"})
        check("delegate.pion_id_builtin", r6d.out.get("key-source") == "builtin" and len(logged(new_log)) == n_before, r6d.out)
        r6e = restore(tmp, ws6, {"pionc": new_pionc, "cc": "none"})
        check("delegate.cc_none_builtin", r6e.out.get("key-source") == "builtin" and len(logged(new_log)) == n_before, r6e.out)
        os.remove(os.path.join(ws6, "pkgs", "a", "pion.lock"))
        os.rename(os.path.join(ws6, "pion.lock"), os.path.join(ws6, "pion.lock.bak"))
        restore(tmp, ws6, {"pionc": new_pionc})
        check("delegate.no_locks_no_flag", "--locks" not in logged(new_log)[-1]["argv"], logged(new_log)[-1])
        os.rename(os.path.join(ws6, "pion.lock.bak"), os.path.join(ws6, "pion.lock"))
        write(os.path.join(ws6, "pkgs", "a", "pion.lock"), b"lock-a\n")
        for name, bad in (
            ("incomplete", json.dumps({"ok": True, "key": "only"})),
            ("not_ok", json.dumps(dict(key_doc, ok=False))),
            ("old_schema", json.dumps({"cas_key": "a", "cas_restore_prefix": "b", "git_key": "c", "git_restore_prefix": "d"})),
            ("not_json", "pion-cas-linux-key"),
        ):
            bad_pionc = mock_pionc(os.path.join(tmp, f"tc-bad-{name}"), key=bad)
            rb = restore(tmp, ws6, {"pionc": bad_pionc, "cc": "none-not"})
            check(f"delegate.{name}_falls_back", rb.proc.returncode == 0 and rb.out.get("key-source") == "builtin", rb.log)

    # Shared CAS/git trees for the save tests (ws is read-only for sections 7-12)
    def seed_cache(base):
        cas = os.path.join(base, "cas")
        git = os.path.join(base, "git")
        for rel in (
            "ssa/unit.ssa", "obj/a.o", "obj/a.o.tmp.77", "testbin/t1", "testmeta/m.tsv", "bin/b1",
            "pins/p", "ssa_tmp/s", "ws_stage/w", "priv_obj/o", "inflight/i", ".pion_ld.1.2/x", ".pion_ws.3.4",
            ".reaping.5", "git/repos/r", "git/trash/t", "git/repos-v2/r2", "index.tsv",
        ):
            write(os.path.join(cas, rel))
        for rel in (
            "repos/r", "repos-v2/r2", "trash/t", "checkouts/c/f", "checkouts/c/src/keep.tmp.1",
            "checkouts/c.tmp.1/f", "sparse/s/f", "pins/x.pin", "top.tmp.9",
        ):
            write(os.path.join(git, rel))
        return cas, git

    def restore_for_save(sub_base, pionc=old_pionc, **env_extra):
        cas, git = seed_cache(sub_base)
        r = restore(tmp, ws, {"pionc": pionc, "cas-dir": cas, "git-dir": git, "cc": "none"}, **env_extra)
        return r, cas, git

    def sec_7_8_9():
        # 7. PR runs never save (and never pack)
        r7, cas7, git7 = restore_for_save(os.path.join(tmp, "s7"))
        s7 = Run(tmp, "save", save_env(r7, GITHUB_REF="refs/pull/12/merge"))
        check("pr.rc", s7.proc.returncode == 0, s7.log)
        check("pr.skip", s7.out.get("save-cas") == "false" and s7.out.get("save-git") == "false", s7.out)
        check("pr.reason", "refs/pull/12/merge" in s7.out.get("skip-reason", ""), s7.out)
        check("pr.no_pack", os.path.exists(os.path.join(cas7, "ssa_tmp", "s")), "pack ran on PR")
        s7b = Run(tmp, "save", save_env(r7, GITHUB_REF="refs/pull/12/merge"), {"save-on-pr": "true"})
        check("pr.save_on_pr", s7b.out.get("save-cas") == "true", s7b.out)

        # 8. Over budget: 1000 + 180 - 1150 = 30 s < 35 s reserve
        r8, cas8, _ = restore_for_save(os.path.join(tmp, "s8"))
        s8 = Run(tmp, "save", save_env(r8, PION_SETUP_NOW="1150"))
        check("budget.skip", s8.out.get("save-cas") == "false" and "budget" in s8.out.get("skip-reason", ""), s8.out)
        check("budget.no_pack", os.path.exists(os.path.join(cas8, "pins", "p")), "pack ran over budget")
        # Without JOB_START_EPOCH the restore step's PION_SETUP_START_EPOCH is the budget origin
        r8b, _, _ = restore_for_save(os.path.join(tmp, "s8b"), PION_SETUP_NOW="2000")
        e8b = {k: v for k, v in save_env(r8b, PION_SETUP_NOW="2060").items() if k != "JOB_START_EPOCH"}
        s8b = Run(tmp, "save", e8b)
        check("budget.start_fallback_saves", s8b.out.get("save-cas") == "true" and "restore step" in s8b.log, (s8b.out, s8b.log))
        s8c = Run(tmp, "save", dict(e8b, PION_SETUP_NOW="2170"))
        check("budget.start_fallback_over_budget", s8c.out.get("save-cas") == "false" and "budget" in s8c.out.get("skip-reason", ""), s8c.out)
        s8d = Run(tmp, "save", {k: v for k, v in e8b.items() if k != "PION_SETUP_START_EPOCH"})
        check("budget.no_epoch_warns_and_skips", s8d.out.get("save-cas") == "false" and "::warning" in s8d.log, (s8d.out, s8d.log))

        # 9. Missing keys (no restore in this job) fail closed
        s9 = Run(tmp, "save", {"JOB_START_EPOCH": "1000", "PION_SETUP_NOW": "1010"})
        check("nokey.fail_closed", s9.proc.returncode == 1 and "mode: restore" in s9.log, s9.log)
        s9b = Run(tmp, "save", save_env(r8, PION_SETUP_CAS_KEY=""))
        check("nokey.empty_cas_key", s9b.proc.returncode == 1, s9b.log)

    def sec_10():
        # 10. Default branch: built-in pack keeps ssa/ and live buckets, drops transient state
        r10, cas10, git10 = restore_for_save(os.path.join(tmp, "s10"))
        s10 = Run(tmp, "save", save_env(r10))
        check("pack.rc", s10.proc.returncode == 0, s10.log)
        check("pack.save", s10.out.get("save-cas") == "true" and s10.out.get("save-git") == "true", s10.out)
        check("pack.outputs", s10.out.get("cas-dir") == cas10 and s10.out.get("git-key") == r10.out.get("git-key"), s10.out)
        for rel in ("ssa/unit.ssa", "obj/a.o", "testbin/t1", "testmeta/m.tsv", "bin/b1", "index.tsv"):
            check(f"pack.keeps.cas/{rel}", os.path.exists(os.path.join(cas10, rel)), rel)
        for rel in ("pins", "ssa_tmp", "ws_stage", "priv_obj", "inflight", ".pion_ld.1.2", ".pion_ws.3.4", ".reaping.5", "obj/a.o.tmp.77", "git/repos", "git/trash", "git/repos-v2"):
            check(f"pack.drops.cas/{rel}", not os.path.lexists(os.path.join(cas10, rel)), rel)
        for rel in ("checkouts/c/f", "checkouts/c/src/keep.tmp.1", "sparse/s/f", "pins/x.pin"):
            check(f"pack.keeps.git/{rel}", os.path.exists(os.path.join(git10, rel)), rel)
        for rel in ("repos", "repos-v2", "trash", "checkouts/c.tmp.1", "top.tmp.9"):
            check(f"pack.drops.git/{rel}", not os.path.lexists(os.path.join(git10, rel)), rel)
        check("pack.report_bytes", '"before_bytes"' in s10.log and '"after_bytes"' in s10.log and '"source": "builtin"' in s10.log, s10.log)

        # 10b. Optional drops + LRU eviction by mtime
        r10b, cas10b, _ = restore_for_save(os.path.join(tmp, "s10b"))
        for i, mt in enumerate((100, 300, 200)):
            write(os.path.join(cas10b, "obj", f"big{i}.o"), b"\0" * (600 * 1024), mtime=mt)
        write(os.path.join(cas10b, "ssa", "unit.syms"), b"f 0 main\n")
        write(os.path.join(cas10b, "ssa", "unit.reach"), b"reach\n")
        write(os.path.join(cas10b, "ssa", "unit.reach.tmp.7"), b"tmp\n")
        write(os.path.join(cas10b, "testbin", "obj.o"), b"obj\n")
        write(os.path.join(cas10b, "testbin", "obj.reach"), b"reach\n")
        write(os.path.join(cas10b, "testbin", "uctmp_deadbeef.o"), b"tmp\n")
        write(os.path.join(cas10b, "testbin", "obj.o.tmp.8"), b"tmp\n")
        s10b = Run(tmp, "save", save_env(r10b), {"drop-ssa": "true", "drop-testbin": "true", "drop-bin": "true", "max-mb": "1"})
        check("lru.rc", s10b.proc.returncode == 0, s10b.log)
        ssa10b = sorted(os.listdir(os.path.join(cas10b, "ssa"))) if os.path.isdir(os.path.join(cas10b, "ssa")) else []
        check("lru.drop_ssa_keeps_syms_and_reach", ssa10b == ["unit.reach", "unit.syms"], ssa10b)
        tb10b = sorted(os.listdir(os.path.join(cas10b, "testbin"))) if os.path.isdir(os.path.join(cas10b, "testbin")) else []
        check("lru.drop_testbin_keeps_obj_and_reach", tb10b == ["obj.o", "obj.reach"], tb10b)
        check("lru.drop_testbin_keeps_testmeta", os.path.isfile(os.path.join(cas10b, "testmeta", "m.tsv")), "testmeta dropped")
        check("lru.drop_bin", not os.path.exists(os.path.join(cas10b, "bin")), "bin kept")
        check("lru.evicts_oldest", not os.path.exists(os.path.join(cas10b, "obj", "big0.o")) and not os.path.exists(os.path.join(cas10b, "obj", "big2.o")), os.listdir(os.path.join(cas10b, "obj")))
        check("lru.keeps_newest", os.path.exists(os.path.join(cas10b, "obj", "big1.o")), os.listdir(os.path.join(cas10b, "obj")))
        s10c = Run(tmp, "save", save_env(r10b), {"max-mb": "-1"})
        check("lru.bad_max_mb", s10c.proc.returncode == 1, s10c.log)

    def sec_11():
        # 11. Hit guards
        r11, _, _ = restore_for_save(os.path.join(tmp, "s11"))
        s11 = Run(tmp, "save", save_env(r11, PION_SETUP_CAS_HIT="true", PION_SETUP_GIT_HIT="true"))
        check("hit.both_skip", s11.out.get("save-cas") == "false" and s11.out.get("save-git") == "false" and "exact cache hit" in s11.out.get("skip-reason", ""), s11.out)
        s11b = Run(tmp, "save", save_env(r11, PION_SETUP_CAS_HIT="false", PION_SETUP_GIT_HIT="true"))
        check("hit.git_only_hit", s11b.out.get("save-cas") == "true" and s11b.out.get("save-git") == "false", s11b.out)
        # 11c. No git dependencies: an empty (or transient-only) git cache dir is never saved
        r11c, cas11c, git11c = restore_for_save(os.path.join(tmp, "s11c"))
        shutil.rmtree(git11c)
        write(os.path.join(git11c, "repos-v2", "r2"))  # dropped by the pack, leaving no regular file
        s11c = Run(tmp, "save", save_env(r11c))
        check("emptygit.rc", s11c.proc.returncode == 0, s11c.log)
        check("emptygit.skip_git", s11c.out.get("save-cas") == "true" and s11c.out.get("save-git") == "false" and s11c.out.get("skip-reason") == "", s11c.out)
        check("emptygit.log", "git cache dir empty; skipping git cache save" in s11c.log, s11c.log)
        shutil.rmtree(git11c)
        s11d = Run(tmp, "save", save_env(r11c))
        check("emptygit.missing_dir", s11d.proc.returncode == 0 and s11d.out.get("save-git") == "false" and s11d.out.get("save-cas") == "true", (s11d.out, s11d.log))
        s11e = Run(tmp, "save", save_env(r11c, PION_SETUP_CAS_HIT="true"))
        check("emptygit.cas_hit_reason", s11e.out.get("save-cas") == "false" and s11e.out.get("save-git") == "false" and "git cache dir empty" in s11e.out.get("skip-reason", ""), s11e.out)
        check("emptygit.cas_hit_no_pack", "setup-pion: pack" not in s11e.log, s11e.log)
        write(os.path.join(git11c, "repos-v2", "r2"))  # transient only: empty once packed
        s11g = Run(tmp, "save", save_env(r11c, PION_SETUP_CAS_HIT="true"))
        check("emptygit.cas_hit_transient_packs", "setup-pion: pack" in s11g.log and not os.path.lexists(os.path.join(git11c, "repos-v2")), s11g.log)
        check("emptygit.cas_hit_transient_reason", s11g.out.get("save-cas") == "false" and s11g.out.get("save-git") == "false" and s11g.out.get("skip-reason") == "exact CAS hit and git cache dir empty", s11g.out)
        write(os.path.join(git11c, "checkouts", "c", "f"))
        s11f = Run(tmp, "save", save_env(r11c))
        check("emptygit.nonempty_saves", s11f.out.get("save-git") == "true" and "git cache dir empty" not in s11f.log, (s11f.out, s11f.log))
        rh = Run(tmp, "record-hits", {"PION_SETUP_CAS_HIT_RAW": "true", "PION_SETUP_GIT_HIT_RAW": ""})
        check("hit.record", rh.genv_kv.get("PION_SETUP_CAS_HIT") == "true" and rh.genv_kv.get("PION_SETUP_GIT_HIT") == "false", rh.genv_kv)

    def sec_12():
        # 12. Delegation to `pionc cache pack-ci --json`
        pack_log = os.path.join(tmp, "pack.log")
        pack_pionc = mock_pionc(os.path.join(tmp, "tc-pack"), key=json.dumps(key_doc), log=pack_log)
        r12, cas12, git12 = restore_for_save(os.path.join(tmp, "s12"), pionc=pack_pionc)
        s12 = Run(tmp, "save", save_env(r12), {"drop-ssa": "true", "drop-testbin": "true", "max-mb": "64"})
        check("packci.rc", s12.proc.returncode == 0, s12.log)
        calls = [c["argv"] for c in logged(pack_log) if c["argv"][:2] == ["cache", "pack-ci"]]
        check(
            "packci.argv",
            calls and calls[-1] == ["cache", "pack-ci", "--cache-dir", cas12, "--git-dir", git12, "--locks", "pion.lock,pkgs/a/pion.lock", "--drop-ssa", "--drop-testbin", "--max-mb", "64", "--json"],
            calls,
        )
        check("packci.no_builtin", os.path.exists(os.path.join(cas12, "ssa_tmp", "s")), "built-in pack also ran")
        # 12a. `working-set: true` passes the restore step's time as `--used-since`
        r12w, cas12w, git12w = restore_for_save(os.path.join(tmp, "s12w"), pionc=pack_pionc, PION_SETUP_NOW="1005")
        check("workingset.restore_epoch", r12w.genv_kv.get("PION_SETUP_RESTORE_EPOCH") == "1005", r12w.genv_kv)
        s12w = Run(tmp, "save", save_env(r12w), {"working-set": "true"})
        calls_w = [c["argv"] for c in logged(pack_log) if c["argv"][:2] == ["cache", "pack-ci"]]
        check(
            "workingset.argv",
            s12w.proc.returncode == 0 and calls_w and calls_w[-1] == ["cache", "pack-ci", "--cache-dir", cas12w, "--git-dir", git12w, "--locks", "pion.lock,pkgs/a/pion.lock", "--used-since", "1005", "--json"],
            calls_w,
        )
        s12d = Run(tmp, "save", save_env(r12w))
        calls_d = [c["argv"] for c in logged(pack_log) if c["argv"][:2] == ["cache", "pack-ci"]]
        check("workingset.off_by_default", s12d.proc.returncode == 0 and calls_d and "--used-since" not in calls_d[-1], calls_d)
        check("packci.source", '"source": "pionc"' in s12.log, s12.log)
        for name, kw in (("rc", {"pack_rc": 1}), ("not_ok", {"pack_ok": False})):
            fail_pionc = mock_pionc(os.path.join(tmp, f"tc-packfail-{name}"), key=json.dumps(key_doc), **kw)
            r12b, cas12b, _ = restore_for_save(os.path.join(tmp, f"s12b-{name}"), pionc=fail_pionc)
            s12b = Run(tmp, "save", save_env(r12b))
            check(f"packci.{name}_falls_back", s12b.proc.returncode == 0 and not os.path.exists(os.path.join(cas12b, "ssa_tmp")) and os.path.exists(os.path.join(cas12b, "ssa", "unit.ssa")), s12b.log)
        # 12c. The built-in fallback never guesses a working set from file times
        r12c, cas12c, _ = restore_for_save(os.path.join(tmp, "s12c"))
        s12c = Run(tmp, "save", save_env(r12c), {"working-set": "true"})
        check(
            "workingset.builtin_keeps_all",
            s12c.proc.returncode == 0 and "built-in pack keeps the whole CAS" in s12c.log and os.path.exists(os.path.join(cas12c, "obj", "a.o")) and os.path.exists(os.path.join(cas12c, "ssa", "unit.ssa")),
            s12c.log,
        )

        # 12d. `git-cache: false` disables git restore/pack/save and isolates CAS keys
        with open(os.path.join(os.path.dirname(SCRIPT), "action.yml"), encoding="utf-8") as f:
            act = f.read()
        act_inputs = act.partition("\ninputs:\n")[2].partition("\noutputs:")[0]
        for in_name, want_def in (
            ("git-cache", "true"),
            ("drop-testmeta", "false"),
            ("drop-testres", "false"),
            ("drop-reachfp", "false"),
            ("drop-cstub", "false"),
            ("require-save", "false"),
            ("partial", "false"),
        ):
            blk = act_inputs.partition(f"\n  {in_name}:\n")[2]
            check(f"contract.action.default.{in_name}", re.match(rf'(?:    .*\n)*?    default: "{want_def}"\n', blk), in_name)
        sha_in_blk = act_inputs.partition("\n  toolchain-sha256:\n")[2].partition("\n  fetch-timeout-s:\n")[0]
        check(
            "contract.action.toolchain_sha256_hint",
            "ci-toolchains-" in sha_in_blk and "SHA256SUMS" in sha_in_blk and "status --rev" in sha_in_blk,
            sha_in_blk,
        )
        restore_cas_step = act.partition("    - name: Restore Pion CAS\n")[2].partition("\n    - name:")[0]
        restore_keys_blk = restore_cas_step.partition("        restore-keys: |\n")[2]
        restore_key_lines = [ln.strip() for ln in restore_keys_blk.splitlines() if ln.strip()]
        check(
            "contract.action.restore_keys_seed_prefix_first",
            restore_key_lines == [
                "${{ steps.keys.outputs.cas-key }}",
                "${{ steps.keys.outputs.cas-lock-prefix }}",
                "${{ steps.keys.outputs.cas-restore-prefix }}",
            ],
            restore_key_lines,
        )
        git_step = act.partition("    - name: Restore Pion git dependency cache\n")[2].partition("\n    - name:")[0]
        check("contract.action.git_restore_if", "if: inputs.mode == 'restore' && steps.keys.outputs.git-cache == 'true'" in git_step, git_step)
        save_cas_step = act.partition("    - name: Save Pion CAS\n")[2].partition("\n    - name:")[0]
        check(
            "contract.action.save_cas_excludes_git",
            "!${{ steps.plan.outputs.cas-dir }}/git" in save_cas_step
            and "!${{ steps.plan.outputs.cas-dir }}/git/**" in save_cas_step,
            save_cas_step,
        )
        check(
            "contract.action.save_cas_id",
            "      id: save-cas\n" in save_cas_step and "      continue-on-error: true\n" in save_cas_step,
            save_cas_step,
        )
        verify_save_step = act.partition("    - name: Verify required CAS save\n")[2].partition("\n    - name:")[0]
        verify_run = verify_save_step.partition("      run: |\n")[2]
        check(
            "contract.action.verify_required_cas_save",
            bool(verify_save_step)
            and "if: inputs.mode == 'save' && inputs.require-save == 'true' && steps.plan.outputs.save-cas == 'true' && steps.save-cas.outcome != 'success'" in verify_save_step
            and "PION_SETUP_CAS_KEY: ${{ steps.plan.outputs.cas-key }}" in verify_save_step
            and "$PION_SETUP_CAS_KEY" in verify_run
            and "${{" not in verify_run,
            verify_save_step,
        )
        # `actions/cache` hashes the lines of `path` into the version of an entry: a restore that names others than the save never hits,
        # though the key is there.
        def cache_paths(step_name, keys):
            step = act.partition(f"    - name: {step_name}\n")[2].partition("\n    - name:")[0]
            block = re.search(r"^        path:(?: \|\n((?:          .+\n)+)| (.+)\n)", step, re.M)
            lines = (block.group(1) or block.group(2)).splitlines() if block else []
            return [line.strip().replace(f"steps.{keys}.outputs.", "") for line in lines]

        for what, restore_step, save_step_name in (
            ("cas", "Restore Pion CAS", "Save Pion CAS"),
            ("git", "Restore Pion git dependency cache", "Save Pion git dependency cache"),
        ):
            asked, kept = cache_paths(restore_step, "keys"), cache_paths(save_step_name, "plan")
            check(f"contract.action.{what}_restore_names_saved_paths", asked and asked == kept, (asked, kept))
        act_outputs = act.partition("\noutputs:\n")[2].partition("\nruns:")[0]
        gc_out_blk = act_outputs.partition("\n  git-cache:\n")[2].partition("\n  ")[0]
        check(
            "contract.action.output_git_cache_fallback",
            "steps.keys.outputs.git-cache || steps.plan.outputs.git-cache" in gc_out_blk,
            gc_out_blk,
        )
        save_step = act.partition("    - name: Plan and pack Pion cache save\n")[2].partition("\n    - name:")[0]
        for env_key, in_key in (
            ("PION_SETUP_IN_GIT_CACHE", "git-cache"),
            ("PION_SETUP_IN_PION_REV", "pion-rev"),
            ("PION_SETUP_IN_DROP_TESTMETA", "drop-testmeta"),
            ("PION_SETUP_IN_DROP_TESTRES", "drop-testres"),
            ("PION_SETUP_IN_DROP_REACHFP", "drop-reachfp"),
            ("PION_SETUP_IN_DROP_CSTUB", "drop-cstub"),
            ("PION_SETUP_IN_REQUIRE_SAVE", "require-save"),
            ("PION_SETUP_IN_PARTIAL", "partial"),
        ):
            check(f"contract.action.save_env.{in_key}", f"{env_key}: ${{{{ inputs.{in_key} }}}}" in save_step, save_step)

        gc_log = os.path.join(tmp, "gc-pack.log")
        gc_pionc = mock_pionc(os.path.join(tmp, "tc-gc"), key=json.dumps(key_doc), log=gc_log)
        r_on = restore(tmp, ws, {"pionc": gc_pionc, "slot": "linux", "cc": "none"})
        r_off, cas_ng, git_ng = restore_for_save(os.path.join(tmp, "s12-nogit"), pionc=old_pionc)
        r_ng = restore(tmp, ws, {"pionc": gc_pionc, "slot": "linux", "cc": "none", "git-cache": "false", "cas-dir": cas_ng, "git-dir": git_ng})
        check("gitcache.builtin.isolated", r_ng.out.get("cas-restore-prefix") != r_on.out.get("cas-restore-prefix") and "-cas.nogit-" in r_ng.out.get("cas-key", "") and "-cas-" in r_on.out.get("cas-key", ""), (r_on.out, r_ng.out))
        check("gitcache.builtin.no_cross_prefix", not r_on.out.get("cas-key", "").startswith(r_ng.out.get("cas-restore-prefix", "?")) and not r_ng.out.get("cas-key", "").startswith(r_on.out.get("cas-restore-prefix", "?")), (r_on.out, r_ng.out))
        check("gitcache.builtin.empty_git_key", r_ng.out.get("git-cache") == "false" and r_ng.out.get("git-key") == "" and r_ng.out.get("git-restore-prefix") == "", r_ng.out)
        check("gitcache.builtin.decoupled_git_dir", bool(r_ng.genv_kv.get("PION_GIT_CACHE_DIR")) and r_ng.genv_kv.get("PION_SETUP_GIT_CACHE") == "false", r_ng.genv_kv)
        # Delegated pionc key path also uses `-cas.nogit-`
        r_ng_p = restore(tmp, ws, {"pionc": gc_pionc, "slot": "linux", "git-cache": "false"})
        key_argv = [c["argv"] for c in logged(gc_log) if c["argv"][:2] == ["cache", "key"]][-1]
        check("gitcache.pionc.prefix", r_ng_p.out.get("key-source") == "pionc" and "--prefix" in key_argv and key_argv[key_argv.index("--prefix") + 1] == "pion-cas.nogit" and r_ng_p.out.get("git-key") == "", (key_argv, r_ng_p.out))
        # Nested cas-dir / git-dir rejected in both directions in restore and save (both branches)
        nest_root = os.path.join(tmp, "s12-nest")
        for label, c_dir, g_dir in (
            ("git_in_cas", os.path.join(nest_root, "a"), os.path.join(nest_root, "a", "git")),
            ("cas_in_git", os.path.join(nest_root, "b", "cas"), os.path.join(nest_root, "b")),
        ):
            r_bad = restore(tmp, ws, {"pionc": old_pionc, "cc": "none", "cas-dir": c_dir, "git-dir": g_dir})
            check(f"disjoint.restore.{label}", r_bad.proc.returncode == 1 and "disjoint" in r_bad.log, r_bad.log)
            s_bad_rk = Run(
                tmp, "save",
                {"_CWD": ws, "GITHUB_REF": "refs/heads/main", "JOB_START_EPOCH": "1000", "PION_SETUP_NOW": "1020"},
                {"pion-rev": "2" * 40, "cc": "none", "cas-dir": c_dir, "git-dir": g_dir},
            )
            check(f"disjoint.save_rekey.{label}", s_bad_rk.proc.returncode == 1 and "disjoint" in s_bad_rk.log, s_bad_rk.log)
            s_bad_env = Run(
                tmp, "save",
                {
                    "_CWD": ws,
                    "GITHUB_REF": "refs/heads/main",
                    "JOB_START_EPOCH": "1000",
                    "PION_SETUP_NOW": "1020",
                    "PION_SETUP_CAS_KEY": "k1",
                    "PION_SETUP_GIT_KEY": "g1",
                    "PION_SETUP_CAS_DIR": c_dir,
                    "PION_SETUP_GIT_DIR": g_dir,
                },
            )
            check(f"disjoint.save_env.{label}", s_bad_env.proc.returncode == 1 and "disjoint" in s_bad_env.log, s_bad_env.log)

        # Save with git-cache disabled from restore (even if save leaves default true): skips git pack and save
        shutil.rmtree(os.path.join(cas_ng, "git"))
        s_ng = Run(tmp, "save", save_env(r_ng))
        pack_argv = [c["argv"] for c in logged(gc_log) if c["argv"][:2] == ["cache", "pack-ci"]][-1]
        check("gitcache.save.skips_git_save", s_ng.proc.returncode == 0 and s_ng.out.get("save-cas") == "true" and s_ng.out.get("save-git") == "false" and s_ng.out.get("git-cache") == "false" and s_ng.out.get("git-key") == "", (s_ng.out, s_ng.log))
        check("gitcache.save.no_locks_and_decoupled_git_dir", "--locks" not in pack_argv and pack_argv[pack_argv.index("--git-dir") + 1] != git_ng, pack_argv)
        # Built-in pack with git-cache: false: fail-closed when cas_dir/git exists (never deletes it); saves clean cas_dir leaving external git_dir untouched
        r_ng_b, cas_ng_b, git_ng_b = restore_for_save(os.path.join(tmp, "s12-nogit-b"), pionc=old_pionc)
        r_ng_b2 = restore(tmp, ws, {"pionc": old_pionc, "cas-dir": cas_ng_b, "git-dir": git_ng_b, "cc": "none", "git-cache": "false"})
        s_ng_nested = Run(tmp, "save", save_env(r_ng_b2))
        check(
            "gitcache.nested_cas_git.fail_closed",
            s_ng_nested.proc.returncode == 0
            and s_ng_nested.out.get("save-cas") == "false"
            and s_ng_nested.out.get("save-git") == "false"
            and s_ng_nested.out.get("git-cache") == "false"
            and "nested git/ inside cas-dir while git-cache=false" in s_ng_nested.out.get("skip-reason", "")
            and "::warning title=setup-pion::skip cache save:" in s_ng_nested.log
            and os.path.exists(os.path.join(cas_ng_b, "git", "repos-v2", "r2"))
            and os.path.exists(os.path.join(cas_ng_b, "ssa_tmp", "s"))
            and os.path.exists(os.path.join(git_ng_b, "repos-v2", "r2")),
            (s_ng_nested.out, s_ng_nested.log),
        )
        shutil.rmtree(os.path.join(cas_ng_b, "git"))
        s_ng_b = Run(tmp, "save", save_env(r_ng_b2))
        check("gitcache.builtin_pack.untouched", s_ng_b.proc.returncode == 0 and s_ng_b.out.get("save-cas") == "true" and s_ng_b.out.get("save-git") == "false" and s_ng_b.out.get("git-cache") == "false" and os.path.exists(os.path.join(git_ng_b, "repos-v2", "r2")), (s_ng_b.out, s_ng_b.log))
        s_ng_hit = Run(tmp, "save", save_env(r_ng_b2, PION_SETUP_CAS_HIT="true"))
        check("gitcache.hit.reason", s_ng_hit.out.get("save-cas") == "false" and s_ng_hit.out.get("save-git") == "false" and s_ng_hit.out.get("git-cache") == "false" and "git-cache disabled" in s_ng_hit.out.get("skip-reason", ""), s_ng_hit.out)
        # Also verify mode: save emits git-cache=true when enabled
        s_gc_on = Run(tmp, "save", save_env(restore_for_save(os.path.join(tmp, "s12-git-on"), pionc=old_pionc)[0]))
        check("gitcache.save.true_output", s_gc_on.proc.returncode == 0 and s_gc_on.out.get("git-cache") == "true", s_gc_on.out)

        # 12e. Pass-through of drop-testmeta/drop-testres/drop-reachfp/drop-cstub + fail-closed
        d_log = os.path.join(tmp, "drop-strict.log")
        d_pionc = mock_pionc(os.path.join(tmp, "tc-drop-strict"), key=json.dumps(key_doc), log=d_log)
        r_d, cas_d, git_d = restore_for_save(os.path.join(tmp, "s12-drop"), pionc=d_pionc)
        s_d0 = Run(tmp, "save", save_env(r_d))
        p0 = [c["argv"] for c in logged(d_log) if c["argv"][:2] == ["cache", "pack-ci"]][-1]
        check("strictdrop.default_off", not any(f in p0 for f in ("--drop-testmeta", "--drop-testres", "--drop-reachfp", "--drop-cstub")), p0)
        s_d1 = Run(tmp, "save", save_env(r_d), {"drop-testmeta": "true", "drop-testres": "true", "drop-reachfp": "true", "drop-cstub": "true"})
        p1 = [c["argv"] for c in logged(d_log) if c["argv"][:2] == ["cache", "pack-ci"]][-1]
        check("strictdrop.all_forwarded", s_d1.proc.returncode == 0 and all(f in p1 for f in ("--drop-testmeta", "--drop-testres", "--drop-reachfp", "--drop-cstub")), (s_d1.log, p1))
        # Fail-closed when older pionc rejects a strict flag, returns ok=false, or is missing
        old_reject = os.path.join(tmp, "tc-old-reject", "bin")
        os.makedirs(old_reject, exist_ok=True)
        old_reject_bin = os.path.join(old_reject, "pionc")
        write(old_reject_bin, b'#!/usr/bin/env python3\nimport json, sys\nprint(json.dumps({"ok": False, "error": "unexpected argument `--drop-cstub` for `pionc cache pack-ci`"}))\nsys.exit(1)\n')
        os.chmod(old_reject_bin, 0o755)
        for label, flag_in, flag_cli, p_bin, extra_env in (
            ("reject_cstub", "drop-cstub", "--drop-cstub", old_reject_bin, {}),
            ("reject_testres", "drop-testres", "--drop-testres", old_pionc, {}),
            ("not_ok_reachfp", "drop-reachfp", "--drop-reachfp", mock_pionc(os.path.join(tmp, "tc-notok-rf"), key=json.dumps(key_doc), pack_ok=False), {}),
            ("missing_testmeta", "drop-testmeta", "--drop-testmeta", "", {"PION_SETUP_PIONC": ""}),
        ):
            r_fc, cas_fc, _ = restore_for_save(os.path.join(tmp, f"s12-fc-{label}"), pionc=(p_bin or old_pionc))
            se_fc = save_env(r_fc, **extra_env)
            s_fc = Run(tmp, "save", se_fc, {flag_in: "true"})
            check(
                f"strictdrop.fail_closed.{label}",
                s_fc.proc.returncode == 0
                and s_fc.out.get("save-cas") == "false"
                and s_fc.out.get("save-git") == "false"
                and flag_cli in s_fc.out.get("skip-reason", "")
                and "::warning title=setup-pion::skip cache save:" in s_fc.log
                and os.path.exists(os.path.join(cas_fc, "ssa_tmp", "s")),
                (s_fc.out, s_fc.log),
            )

        # 12f. Default-branch pre-warm (`mode: save` + `pion-rev`) matches PR `mode: restore`
        rev_old = "1" * 40
        rev_new = "2" * 40
        r_pr = restore(tmp, ws, {"pion-rev": rev_new, "slot": "linux", "cc": "none"})
        r_pr_id = restore(tmp, ws, {"pion-id": rev_new, "slot": "linux", "cc": "none"})
        check("prewarm.restore_rev_matches_pion_id", r_pr.proc.returncode == 0 and r_pr.out.get("cas-key") == r_pr_id.out.get("cas-key") and r_pr.out.get("git-key") == r_pr_id.out.get("git-key"), (r_pr.out, r_pr_id.out))
        pw_cas, pw_git = seed_cache(os.path.join(tmp, "s12-prewarm"))
        pw_env = {
            "_CWD": ws,
            "GITHUB_REF": "refs/heads/main",
            "JOB_START_EPOCH": "1000",
            "PION_SETUP_NOW": "1020",
        }
        s_pw = Run(tmp, "save", pw_env, {"pion-rev": rev_new, "slot": "linux", "cc": "none", "locks": "**/pion.lock", "cas-dir": pw_cas, "git-dir": pw_git})
        check("prewarm.standalone_save_matches_pr", s_pw.proc.returncode == 0 and s_pw.out.get("save-cas") == "true" and s_pw.out.get("cas-key") == r_pr.out.get("cas-key") and s_pw.out.get("git-key") == r_pr.out.get("git-key"), (s_pw.out, s_pw.log, r_pr.out))
        # Standalone pre-warm save with prefix, refresh-hours and locks omitted still defaults to pion / 24 / **/pion.lock.
        s_pw_def = Run(tmp, "save", pw_env, {"pion-rev": rev_new, "slot": "linux", "cc": "none", "cas-dir": pw_cas, "git-dir": pw_git})
        check(
            "prewarm.standalone_save_defaults_without_restore",
            s_pw_def.proc.returncode == 0
            and s_pw_def.out.get("save-cas") == "true"
            and s_pw_def.out.get("cas-key") == r_pr.out.get("cas-key")
            and s_pw_def.out.get("cas-key", "").endswith(f"-{DAY}")
            and s_pw_def.out.get("git-key") == r_pr.out.get("git-key")
            and s_pw_def.out.get("cas-key", "").startswith("pion-cas-linux-"),
            (s_pw_def.out, s_pw_def.log, r_pr.out),
        )
        # Re-keying after restoring old rev (even on exact hit for old rev) still saves the new rev
        r_old, cas_rk, git_rk = restore_for_save(os.path.join(tmp, "s12-rekey"), pionc=old_pionc)
        r_old2 = restore(tmp, ws, {"pion-rev": rev_old, "slot": "linux", "cc": "none", "cas-dir": cas_rk, "git-dir": git_rk})
        s_rk = Run(tmp, "save", save_env(r_old2, _CWD=ws, PION_SETUP_CAS_HIT="true", PION_SETUP_GIT_HIT="true"), {"pion-rev": rev_new, "slot": "linux", "cc": "none", "locks": "**/pion.lock"})
        check("prewarm.rekey_overrides_old_hit", s_rk.proc.returncode == 0 and s_rk.out.get("save-cas") == "true" and s_rk.out.get("cas-key") == r_pr.out.get("cas-key") and s_rk.out.get("cas-key") != r_old2.out.get("cas-key"), (s_rk.out, r_old2.out))
        s_pw_pr = Run(tmp, "save", dict(pw_env, GITHUB_REF="refs/pull/99/merge"), {"pion-rev": rev_new, "slot": "linux", "cc": "none", "cas-dir": pw_cas, "git-dir": pw_git})
        check("prewarm.blocked_on_pr_ref", s_pw_pr.proc.returncode == 0 and s_pw_pr.out.get("save-cas") == "false" and s_pw_pr.out.get("save-git") == "false", s_pw_pr.out)
        r_bad_rev = restore(tmp, ws, {"pion-rev": "main", "cc": "none"})
        check("prewarm.rejects_non_sha_rev", r_bad_rev.proc.returncode == 1 and "40-hex" in r_bad_rev.log, r_bad_rev.log)
        r_conflict = restore(tmp, ws, {"pion-rev": rev_new, "pion-id": rev_old, "cc": "none"})
        check("prewarm.rejects_conflicting_id_rev", r_conflict.proc.returncode == 1 and "conflicts" in r_conflict.log, r_conflict.log)

        # 12g. `require-save: true` fails on any non-hit skip instead of reporting green
        r_rs_bud, _, _ = restore_for_save(os.path.join(tmp, "s12-rs-bud"), pionc=old_pionc)
        s_rs_bud = Run(tmp, "save", save_env(r_rs_bud, PION_SETUP_NOW="1150"), {"require-save": "true"})
        check(
            "require_save.budget_skip_fails",
            s_rs_bud.proc.returncode != 0
            and "::error title=setup-pion::require-save=true" in s_rs_bud.log
            and s_rs_bud.out.get("save-cas") == "false"
            and "budget" in s_rs_bud.out.get("skip-reason", ""),
            (s_rs_bud.proc.returncode, s_rs_bud.out, s_rs_bud.log),
        )
        r_rs_pr, _, _ = restore_for_save(os.path.join(tmp, "s12-rs-pr"), pionc=old_pionc)
        s_rs_pr = Run(tmp, "save", save_env(r_rs_pr, GITHUB_REF="refs/pull/42/merge"), {"require-save": "true"})
        check(
            "require_save.pr_ref_skip_fails",
            s_rs_pr.proc.returncode != 0
            and "::error title=setup-pion::require-save=true" in s_rs_pr.log
            and s_rs_pr.out.get("save-cas") == "false",
            (s_rs_pr.proc.returncode, s_rs_pr.out, s_rs_pr.log),
        )
        r_rs_sd, _, _ = restore_for_save(os.path.join(tmp, "s12-rs-sd"), pionc=old_pionc)
        s_rs_sd = Run(tmp, "save", save_env(r_rs_sd), {"drop-cstub": "true", "require-save": "true"})
        check(
            "require_save.strict_drop_fails",
            s_rs_sd.proc.returncode != 0
            and "::error title=setup-pion::require-save=true" in s_rs_sd.log
            and s_rs_sd.out.get("save-cas") == "false"
            and "--drop-cstub" in s_rs_sd.out.get("skip-reason", ""),
            (s_rs_sd.proc.returncode, s_rs_sd.out, s_rs_sd.log),
        )
        _, cas_rs_ng, git_rs_ng = restore_for_save(os.path.join(tmp, "s12-rs-ng"), pionc=old_pionc)
        r_rs_ng = restore(tmp, ws, {"pionc": old_pionc, "cas-dir": cas_rs_ng, "git-dir": git_rs_ng, "cc": "none", "git-cache": "false"})
        s_rs_ng = Run(tmp, "save", save_env(r_rs_ng), {"require-save": "true"})
        check(
            "require_save.nested_git_fails",
            s_rs_ng.proc.returncode != 0
            and "::error title=setup-pion::require-save=true" in s_rs_ng.log
            and s_rs_ng.out.get("save-cas") == "false"
            and "nested git/" in s_rs_ng.out.get("skip-reason", ""),
            (s_rs_ng.proc.returncode, s_rs_ng.out, s_rs_ng.log),
        )
        r_rs_ok, _, _ = restore_for_save(os.path.join(tmp, "s12-rs-ok"), pionc=old_pionc)
        s_rs_ok = Run(tmp, "save", save_env(r_rs_ok), {"require-save": "true"})
        check(
            "require_save.save_cas_true_passes",
            s_rs_ok.proc.returncode == 0 and s_rs_ok.out.get("save-cas") == "true",
            (s_rs_ok.proc.returncode, s_rs_ok.out, s_rs_ok.log),
        )
        r_rs_hit_on, _, _ = restore_for_save(os.path.join(tmp, "s12-rs-hit-on"), pionc=old_pionc)
        s_rs_hit_on = Run(tmp, "save", save_env(r_rs_hit_on, PION_SETUP_CAS_HIT="true", PION_SETUP_GIT_HIT="true"), {"require-save": "true"})
        _, cas_rs_ho, git_rs_ho = restore_for_save(os.path.join(tmp, "s12-rs-hit-off"), pionc=old_pionc)
        r_rs_hit_off = restore(tmp, ws, {"pionc": old_pionc, "cas-dir": cas_rs_ho, "git-dir": git_rs_ho, "cc": "none", "git-cache": "false"})
        s_rs_hit_off = Run(tmp, "save", save_env(r_rs_hit_off, PION_SETUP_CAS_HIT="true"), {"require-save": "true"})
        check(
            "require_save.exact_cas_hit_passes",
            s_rs_hit_on.proc.returncode == 0
            and s_rs_hit_on.out.get("save-cas") == "false"
            and "satisfied by exact CAS hit" in s_rs_hit_on.log
            and s_rs_hit_off.proc.returncode == 0
            and s_rs_hit_off.out.get("save-cas") == "false"
            and "satisfied by exact CAS hit" in s_rs_hit_off.log,
            ((s_rs_hit_on.proc.returncode, s_rs_hit_on.out, s_rs_hit_on.log), (s_rs_hit_off.proc.returncode, s_rs_hit_off.out, s_rs_hit_off.log)),
        )
        _, cas_rs_rk, git_rs_rk = restore_for_save(os.path.join(tmp, "s12-rs-rk"), pionc=old_pionc)
        r_rs_rk_old = restore(tmp, ws, {"pion-rev": rev_old, "slot": "linux", "cc": "none", "cas-dir": cas_rs_rk, "git-dir": git_rs_rk})
        s_rs_rk = Run(
            tmp, "save",
            save_env(r_rs_rk_old, _CWD=ws, PION_SETUP_CAS_HIT="true", PION_SETUP_GIT_HIT="true", PION_SETUP_NOW="1150"),
            {"pion-rev": rev_new, "slot": "linux", "cc": "none", "locks": "**/pion.lock", "require-save": "true"},
        )
        check(
            "require_save.rekey_budget_skip_fails",
            s_rs_rk.proc.returncode != 0
            and "::error title=setup-pion::require-save=true" in s_rs_rk.log
            and s_rs_rk.out.get("save-cas") == "false"
            and "budget" in s_rs_rk.out.get("skip-reason", ""),
            (s_rs_rk.proc.returncode, s_rs_rk.out, s_rs_rk.log),
        )

        # 12h. `partial: true` saves `<cas_key>-seed` so same-bucket full runs still save `<cas_key>`
        r_p_cold, _, _ = restore_for_save(os.path.join(tmp, "s12-partial-cold"), pionc=old_pionc)
        base_pk = r_p_cold.out.get("cas-key", "")
        s_p_cold = Run(tmp, "save", save_env(r_p_cold), {"partial": "true", "require-save": "true"})
        seed_pk = f"{base_pk}-seed"
        check(
            "partial.cold_saves_seed",
            s_p_cold.proc.returncode == 0
            and s_p_cold.out.get("save-cas") == "true"
            and s_p_cold.out.get("cas-key") == seed_pk
            and seed_pk.startswith(base_pk),
            (s_p_cold.proc.returncode, s_p_cold.out, s_p_cold.log),
        )
        # Same-bucket restore matches `<cas_key>` prefix against `<cas_key>-seed` (cache-hit=false);
        # subsequent full save (`partial: false`) writes exact `<cas_key>`.
        r_p_full, _, _ = restore_for_save(os.path.join(tmp, "s12-partial-full"), pionc=old_pionc)
        full_pk = r_p_full.out.get("cas-key", "")
        hits_p = Run(tmp, "record-hits", {"PION_SETUP_CAS_HIT_RAW": "false", "PION_SETUP_GIT_HIT_RAW": "true"})
        s_p_full = Run(tmp, "save", save_env(r_p_full, **hits_p.genv_kv), {"partial": "false", "require-save": "true"})
        check(
            "partial.full_after_seed_saves_exact",
            full_pk == base_pk
            and hits_p.genv_kv.get("PION_SETUP_CAS_HIT") == "false"
            and s_p_full.proc.returncode == 0
            and s_p_full.out.get("save-cas") == "true"
            and s_p_full.out.get("cas-key") == base_pk,
            (hits_p.genv_kv, s_p_full.out, s_p_full.log),
        )
        # Exact hit on full `<cas_key>` skips saving even when `partial: true` (no redundant `-seed`).
        r_p_hit, _, _ = restore_for_save(os.path.join(tmp, "s12-partial-hit"), pionc=old_pionc)
        s_p_hit = Run(tmp, "save", save_env(r_p_hit, PION_SETUP_CAS_HIT="true", PION_SETUP_GIT_HIT="true"), {"partial": "true", "require-save": "true"})
        check(
            "partial.exact_hit_skips_save",
            s_p_hit.proc.returncode == 0
            and s_p_hit.out.get("save-cas") == "false"
            and s_p_hit.out.get("cas-key") == r_p_hit.out.get("cas-key")
            and "satisfied by exact CAS hit" in s_p_hit.log,
            (s_p_hit.proc.returncode, s_p_hit.out, s_p_hit.log),
        )
        # Already suffixed `-seed` never turns into `-seed-seed`.
        r_p_dup, _, _ = restore_for_save(os.path.join(tmp, "s12-partial-dup"), pionc=old_pionc)
        s_p_dup = Run(tmp, "save", save_env(r_p_dup, PION_SETUP_CAS_KEY=f"{r_p_dup.out['cas-key']}-seed"), {"partial": "true"})
        check(
            "partial.no_double_seed_suffix",
            s_p_dup.proc.returncode == 0
            and s_p_dup.out.get("save-cas") == "true"
            and s_p_dup.out.get("cas-key") == f"{r_p_dup.out['cas-key']}-seed"
            and not s_p_dup.out.get("cas-key", "").endswith("-seed-seed"),
            (s_p_dup.out, s_p_dup.log),
        )
        # Re-keying to a new rev with `partial: true` still saves `<new_cas_key>-seed` despite an exact old hit.
        _, cas_p_rk, git_p_rk = restore_for_save(os.path.join(tmp, "s12-partial-rekey"), pionc=old_pionc)
        r_p_old = restore(tmp, ws, {"pion-rev": rev_old, "slot": "linux", "cc": "none", "cas-dir": cas_p_rk, "git-dir": git_p_rk})
        s_p_rk = Run(
            tmp, "save",
            save_env(r_p_old, _CWD=ws, PION_SETUP_CAS_HIT="true", PION_SETUP_GIT_HIT="true"),
            {"pion-rev": rev_new, "slot": "linux", "cc": "none", "locks": "**/pion.lock", "partial": "true", "require-save": "true"},
        )
        check(
            "partial.rekey_overrides_old_hit_with_seed",
            s_p_rk.proc.returncode == 0
            and s_p_rk.out.get("save-cas") == "true"
            and s_p_rk.out.get("cas-key") == f"{r_pr.out['cas-key']}-seed",
            (s_p_rk.out, s_p_rk.log, r_pr.out),
        )
        # `partial: true` + `require-save: true` still fails closed on a budget skip.
        r_p_bud, _, _ = restore_for_save(os.path.join(tmp, "s12-partial-bud"), pionc=old_pionc)
        s_p_bud = Run(tmp, "save", save_env(r_p_bud, PION_SETUP_NOW="1150"), {"partial": "true", "require-save": "true"})
        check(
            "partial.require_save_budget_skip_fails",
            s_p_bud.proc.returncode != 0
            and s_p_bud.out.get("save-cas") == "false"
            and s_p_bud.out.get("cas-key") == f"{r_p_bud.out['cas-key']}-seed"
            and "budget" in s_p_bud.out.get("skip-reason", ""),
            (s_p_bud.proc.returncode, s_p_bud.out, s_p_bud.log),
        )

    return (sec_1_to_5, sec_6, refresh_tests, sec_7_8_9, sec_10, sec_11, sec_12)


def shim_section(tmp, ws, old_pionc, empty_path):
    """Section 13: the unzip shim `restore` installs on Windows runners only, run through cmd.exe
    there (elsewhere its POSIX twin): PION_SETUP_TEST_ONLY=host runs it on Windows alone."""
    # 13. Windows unzip shim
    r13 = restore(tmp, ws, {"pionc": old_pionc, "cc": "none", "win-unzip-shim": "true"}, RUNNER_OS="Windows", PATH=empty_path)
    check("shim.rc", r13.proc.returncode == 0, r13.log)
    shim_dir = os.path.join(r13.env["RUNNER_TEMP"], "pion-unzip-shim")
    gp = open(r13.gpath).read().split("\n") if os.path.exists(r13.gpath) else []
    check("shim.github_path", [x for x in gp if x] == [shim_dir], gp)
    check("shim.files", os.path.isfile(os.path.join(shim_dir, "unzip")) and os.path.isfile(os.path.join(shim_dir, "unzip.cmd")), os.listdir(shim_dir) if os.path.isdir(shim_dir) else "missing")
    if os.path.isfile(os.path.join(shim_dir, "unzip.cmd")):
        cmd_text = open(os.path.join(shim_dir, "unzip.cmd"), newline="").read()
        check("shim.cmd_native_paths", cmd_text == f'@"{PY}" "{os.path.join(shim_dir, "setup-pion-ci.py")}" unzip %*\r\n', repr(cmd_text))
    r13n = restore(tmp, ws, {"pionc": old_pionc, "cc": "none", "win-unzip-shim": "true"}, RUNNER_OS="Linux", PATH=empty_path)
    check("shim.linux_noop", not os.path.exists(r13n.gpath), "shim installed on Linux")
    r13o = restore(tmp, ws, {"pionc": old_pionc, "cc": "none", "win-unzip-shim": "false"}, RUNNER_OS="Windows", PATH=empty_path)
    check("shim.off_noop", not os.path.exists(r13o.gpath), "shim installed with input off")

    zdir = os.path.join(tmp, "zips")
    os.makedirs(zdir)
    good_zip = os.path.join(zdir, "good.zip")
    with zipfile.ZipFile(good_zip, "w") as zf:
        zf.writestr("pkg/", "")
        zf.writestr("pkg/a.txt", "hello")
        info = zipfile.ZipInfo("pkg/bin/tool")
        info.external_attr = (stat.S_IFREG | 0o755) << 16
        zf.writestr(info, "#!/bin/sh\n")

    # Windows exercises the real unzip.cmd through cmd.exe for core quoting/overwrite/zipslip
    # cases; the remaining option/evil variants run setup-pion-ci.py unzip through py_run.
    shim = os.path.join(shim_dir, "unzip.cmd" if WIN else "unzip")
    shim_py = os.path.join(shim_dir, "setup-pion-ci.py")

    def unzip(args, real=False):
        if WIN and not real and os.path.isfile(shim_py):
            return py_run([PY, shim_py, "unzip", *args], cwd=zdir)
        return subprocess.run([shim, *args], capture_output=True, text=True, cwd=zdir)

    u1 = unzip(["-q", "-d", "out1", "--", "good.zip"], real=True)
    check("unzip.extract", u1.returncode == 0 and os.path.isfile(os.path.join(zdir, "out1", "pkg", "a.txt")) and open(os.path.join(zdir, "out1", "pkg", "a.txt")).read() == "hello", u1.stderr)
    if not WIN:
        check("unzip.exec_bit", os.access(os.path.join(zdir, "out1", "pkg", "bin", "tool"), os.X_OK), "exec bit lost")
    u2 = unzip(["-q", "-d", "out1", "good.zip"], real=True)
    check("unzip.no_overwrite_without_o", u2.returncode == 1 and "exists" in u2.stderr, u2.stderr)
    u3 = unzip(["-qo", "-d", "out1", "good.zip"], real=True)
    check("unzip.overwrite_qo", u3.returncode == 0, u3.stderr)
    u4 = unzip(["-oq", "good.zip", "-d", "out2"], real=True)
    check("unzip.oq_after_archive", u4.returncode == 0 and os.path.isfile(os.path.join(zdir, "out2", "pkg", "a.txt")), u4.stderr)
    for bad in (["-x", "good.zip"], ["-l", "good.zip"], ["-qj", "good.zip"], ["--help"]):
        ub = unzip(bad)
        check(f"unzip.unknown_option.{bad[0]}", ub.returncode == 2 and "unsupported option" in ub.stderr, (ub.returncode, ub.stderr))
    um = unzip(["good.zip", "pkg/a.txt"])
    check("unzip.member_selection_rejected", um.returncode == 2, um.stderr)
    ud = unzip(["good.zip", "-d"])
    check("unzip.d_without_dir", ud.returncode == 2, ud.stderr)
    for i, evil_name in enumerate(("../evil.txt", "pkg/../../evil.txt", "/abs/evil.txt", "C:/evil.txt", "..\\evil.txt")):
        evil_zip = os.path.join(zdir, f"evil{i}.zip")
        with zipfile.ZipFile(evil_zip, "w") as zf:
            zf.writestr("ok.txt", "ok")
            zf.writestr(evil_name, "pwned")
        ue = unzip(["-o", "-d", "out3", f"evil{i}.zip"], real=(i == 0))
        check(f"unzip.zipslip.{evil_name}", ue.returncode == 3 and "refusing" in ue.stderr, (ue.returncode, ue.stderr))
        check(f"unzip.zipslip_nothing_written.{evil_name}", not os.path.exists(os.path.join(zdir, "evil.txt")) and not os.path.exists(os.path.join(zdir, "out3", "ok.txt")), "partial extraction")
    link_zip = os.path.join(zdir, "link.zip")
    with zipfile.ZipFile(link_zip, "w") as zf:
        info = zipfile.ZipInfo("lnk")
        info.external_attr = (stat.S_IFLNK | 0o777) << 16
        zf.writestr(info, "/etc/passwd")
    ul = unzip(["-o", "-d", "out4", "link.zip"])
    check("unzip.symlink_rejected", ul.returncode == 3, (ul.returncode, ul.stderr))
    os.makedirs(os.path.join(zdir, "out5"))
    try:
        os.symlink(tmp, os.path.join(zdir, "out5", "escape"), target_is_directory=True)
        have_symlink = True
    except (OSError, NotImplementedError):
        have_symlink = False  # unprivileged Windows
    if have_symlink:
        esc_zip = os.path.join(zdir, "esc.zip")
        with zipfile.ZipFile(esc_zip, "w") as zf:
            zf.writestr("escape/pwned.txt", "x")
        us = unzip(["-o", "-d", "out5", "esc.zip"])
        check("unzip.symlinked_dir_escape_rejected", us.returncode == 3 and not os.path.exists(os.path.join(tmp, "pwned.txt")), (us.returncode, us.stderr))
    shutil.rmtree(zdir, ignore_errors=True)



def real_pionc_section(tmp):
    """Section 14: the contract of a real pionc built for this host (PION_TEST_REAL_PIONC)."""
    # 14. Contract check against a real pionc (`pionc cache key` / `pionc cache pack-ci`, SPEC.md)
    if REAL_PIONC:
        real = os.path.abspath(REAL_PIONC)
        rws = os.path.join(tmp, "real-ws")
        os.makedirs(rws)
        rcas, rgit = os.path.join(tmp, "real", "cas"), os.path.join(tmp, "real", "git")
        bare = "0" * 63 + "1" + ".git"
        for rel in ("ssa/unit.ssa", "ssa/abc.ssa.tmp.1796000000000_0123456789ab", "ssa/.pion_ld.99999.5/w.ssa"):
            write(os.path.join(rcas, rel))
        write(os.path.join(rgit, "repos-v2", bare, "HEAD"), b"ref: refs/heads/main\n")
        # A reusable checkout survives pack-ci (the bare mirror does not), so the git cache is saved.
        write(os.path.join(rgit, "checkouts", "a" * 40, "pion.toml"), b"[package]\n")
        rr = restore(tmp, rws, {"pionc": real, "slot": "real", "cas-dir": rcas, "git-dir": rgit}, keep_toolchain_env=True)
        ro = rr.out
        check("real.restore_rc", rr.proc.returncode == 0, rr.log)
        check("real.key_source_pionc", ro.get("key-source") == "pionc", rr.log)
        check("real.restore_prefix_shape", ro.get("cas-restore-prefix", "").startswith("pion-cas-real-"), ro)
        check("real.lock_prefix", ro.get("cas-lock-prefix", "").startswith(ro.get("cas-restore-prefix", "?")) and ro.get("cas-lock-prefix", "").endswith("-none-"), ro)
        check("real.cas_key_day", ro.get("cas-key") == ro.get("cas-lock-prefix", "?") + DAY, ro)
        check("real.git_key", ro.get("git-key", "").startswith(ro.get("git-restore-prefix", "?")) and ro.get("git-key", "").endswith("-none"), ro)
        rr2 = restore(tmp, rws, {"pionc": real, "slot": "real", "cas-dir": rcas, "git-dir": rgit}, keep_toolchain_env=True, ImageVersion="20991231.9")
        check("real.image_version_invariant", rr2.out.get("cas-key") == ro.get("cas-key"), (rr2.out, ro))
        rs = Run(tmp, "save", save_env(rr), keep_toolchain_env=True)
        check("real.save_rc", rs.proc.returncode == 0, rs.log)
        check("real.pack_source_pionc", '"source": "pionc"' in rs.log and '"action": "pack-ci"' in rs.log, rs.log)
        check("real.save_outputs", rs.out.get("save-cas") == "true" and rs.out.get("save-git") == "true", rs.out)
        check("real.keeps_checkout", os.path.isfile(os.path.join(rgit, "checkouts", "a" * 40, "pion.toml")), rs.log)
        check("real.keeps_ssa", os.path.isfile(os.path.join(rcas, "ssa", "unit.ssa")), "ssa/unit.ssa removed")
        check("real.drops_tmp", not os.path.lexists(os.path.join(rcas, "ssa", "abc.ssa.tmp.1796000000000_0123456789ab")) and not os.path.lexists(os.path.join(rcas, "ssa", ".pion_ld.99999.5")), os.listdir(os.path.join(rcas, "ssa")))
        check("real.drops_bare_mirrors", not os.path.lexists(os.path.join(rgit, "repos-v2", bare)), rs.log)
        # Real pionc strict drops (`--drop-cstub`, `--drop-testres`, `--drop-reachfp`, `--drop-testmeta`) + `git-cache: false`
        ch1 = "a" * 64
        ch2 = "b" * 64
        oh1 = "d" * 64
        for rel, data in (
            (f"obj/cstub_{ch1}.o", b"cstub"),
            (f"obj/cstub_{ch1}.pionscan", b"pscan-v2:0\n"),
            (f"obj/cstub_dep_{ch2}.deps", b"deps"),
            (f"obj/{oh1}.o", b"ordobj"),
            (f"sig/{oh1}.pionsig", b"sigtxt"),
            (f"ssa/{oh1}.ssa", b"ssatxt"),
            ("testmeta/t.tsv", b"meta"),
            (f"testres/{oh1}", b"pass"),
            (f"reachfp/{oh1}", b"fp"),
        ):
            write(os.path.join(rcas, rel), data)
        write(os.path.join(rgit, "repos-v2", bare, "HEAD"), b"ref: refs/heads/main\n")
        rr_ng = restore(tmp, rws, {"pionc": real, "slot": "real", "cas-dir": rcas, "git-dir": rgit, "git-cache": "false"}, keep_toolchain_env=True)
        check("real.nogit_isolated", rr_ng.proc.returncode == 0 and "-cas.nogit-" in rr_ng.out.get("cas-key", "") and rr_ng.out.get("git-cache") == "false", rr_ng.out)
        rs_ng = Run(tmp, "save", save_env(rr_ng), {"drop-testmeta": "true", "drop-testres": "true", "drop-reachfp": "true", "drop-cstub": "true"}, keep_toolchain_env=True)
        check("real.strict_drop_rc", rs_ng.proc.returncode == 0 and rs_ng.out.get("save-cas") == "true" and rs_ng.out.get("save-git") == "false", (rs_ng.out, rs_ng.log))
        check("real.strict_drop_cstub_removed", not any(os.path.exists(os.path.join(rcas, p)) for p in (f"obj/cstub_{ch1}.o", f"obj/cstub_{ch1}.pionscan", f"obj/cstub_dep_{ch2}.deps", "testmeta/t.tsv", f"testres/{oh1}", f"reachfp/{oh1}")), rs_ng.log)
        check("real.strict_drop_keeps_ordinary", all(os.path.isfile(os.path.join(rcas, p)) for p in (f"obj/{oh1}.o", f"sig/{oh1}.pionsig", f"ssa/{oh1}.ssa")), rs_ng.log)
        check("real.nogit_leaves_bare_mirror", os.path.isfile(os.path.join(rgit, "repos-v2", bare, "HEAD")), rs_ng.log)


def http_retry_tests(tmp):
    """Deterministic loopback tests for setup-pion-ci.py http_get/http_head bounded retries."""
    import urllib.error

    sp = load_module(SCRIPT, "setup_pion_http_retry")
    counts = {}
    counts_lock = threading.Lock()
    payload = b"hello-retry-payload-" * 32
    want_sha = hashlib.sha256(payload).hexdigest()

    def hit(path):
        with counts_lock:
            counts[path] = counts.get(path, 0) + 1
            return counts[path]

    class RetryHandler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *args):
            pass

        def _send(self, code, body=b"", cl=None):
            self.send_response(code)
            self.send_header("Content-Length", str(len(body) if cl is None else cl))
            self.send_header("Connection", "close")
            self.end_headers()
            if body:
                try:
                    self.wfile.write(body)
                    self.wfile.flush()
                except OSError:
                    pass

        def do_HEAD(self):
            n = hit("HEAD " + self.path)
            if self.path == "/head-503-then-ok":
                self._send(503 if n == 1 else 200, b"", cl=0)
            else:
                self._send(404, b"", cl=0)

        def do_GET(self):
            n = hit("GET " + self.path)
            if self.path == "/timeout-then-ok":
                if n == 1:
                    time.sleep(0.9)
                try:
                    self._send(200, payload)
                except OSError:
                    pass
            elif self.path == "/503-then-ok":
                self._send(503, b"busy") if n == 1 else self._send(200, payload)
            elif self.path == "/trunc-then-ok":
                if n == 1:
                    self._send(200, b"DIRTY-PARTIAL", cl=len(payload))
                else:
                    self._send(200, payload)
            elif self.path == "/trunc-sink-custom":
                if n == 1:
                    self._send(200, b"PARTIAL-CUSTOM", cl=len(payload))
                else:
                    self._send(200, payload)
            elif self.path == "/trunc-sink-noreset":
                if n == 1:
                    self._send(200, b"PARTIAL-NORESET", cl=len(payload))
                else:
                    self._send(200, payload)
            elif self.path == "/always-500":
                self._send(500, b"err")
            elif self.path == "/get-404":
                self._send(404, b"missing")
            elif self.path == "/get-403":
                self._send(403, b"forbidden")
            elif self.path == "/deadline-503":
                self._send(503, b"busy")
            else:
                self._send(404, b"nope")

    srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), RetryHandler)
    srv.daemon_threads = True
    t = threading.Thread(target=srv.serve_forever, daemon=True)
    t.start()
    base = f"http://127.0.0.1:{srv.server_address[1]}"
    try:
        # 1a. TimeoutError on attempt 1 -> success on attempt 2
        body, sha = sp.http_get(base + "/timeout-then-ok", time.monotonic() + 10.0, 4096,
                                read_timeout=0.35, max_attempts=3, retry_delays=(0.02, 0.05))
        check("http_retry.get_timeout_then_ok",
              body == payload and sha == want_sha and counts.get("GET /timeout-then-ok") == 2,
              (counts.get("GET /timeout-then-ok"), sha))

        # 1b. HTTP 503 on attempt 1 -> success on attempt 2 (sink=None)
        body, sha = sp.http_get(base + "/503-then-ok", time.monotonic() + 3.0, 4096,
                                max_attempts=3, retry_delays=(0.02, 0.05))
        check("http_retry.get_503_then_ok",
              body == payload and sha == want_sha and counts.get("GET /503-then-ok") == 2,
              (counts.get("GET /503-then-ok"), sha))

        # 1c. Truncated response on attempt 1 -> file sink seek(0)+truncate(0) -> clean attempt 2
        sink_path = os.path.join(tmp, "retry-sink.bin")
        with open(sink_path, "w+b") as sf:
            body, sha = sp.http_get(base + "/trunc-then-ok", time.monotonic() + 3.0, 4096,
                                    sink=sf, max_attempts=3, retry_delays=(0.02, 0.05))
        got_file = open(sink_path, "rb").read()
        check("http_retry.get_trunc_file_sink_clean",
              body is None and got_file == payload and sha == want_sha
              and hashlib.sha256(got_file).hexdigest() == want_sha
              and counts.get("GET /trunc-then-ok") == 2,
              (len(got_file), counts.get("GET /trunc-then-ok"), sha))

        # 1d. Custom reset() sink resets and retries cleanly
        class CustomSink:
            def __init__(self):
                self.buf = bytearray()
                self.resets = 0

            def write(self, b):
                self.buf.extend(b)

            def reset(self):
                self.resets += 1
                self.buf.clear()

        cs = CustomSink()
        body, sha = sp.http_get(base + "/trunc-sink-custom", time.monotonic() + 3.0, 4096,
                                sink=cs, max_attempts=3, retry_delays=(0.02, 0.05))
        check("http_retry.get_custom_reset_sink",
              body is None and bytes(cs.buf) == payload and sha == want_sha and cs.resets == 1
              and counts.get("GET /trunc-sink-custom") == 2,
              (len(cs.buf), cs.resets, counts.get("GET /trunc-sink-custom")))

        # 1e. Non-resettable sink with total > 0 fails closed (1 attempt only)
        class BadSink:
            def write(self, b):
                pass

        try:
            sp.http_get(base + "/trunc-sink-noreset", time.monotonic() + 3.0, 4096,
                        sink=BadSink(), max_attempts=3, retry_delays=(0.02, 0.05))
            nr_err = ""
        except sp.ToolchainMiss as e:
            nr_err = e.reason
        check("http_retry.get_nonresettable_sink_fail_closed",
              "connection closed after" in nr_err and counts.get("GET /trunc-sink-noreset") == 1,
              (nr_err, counts.get("GET /trunc-sink-noreset")))

        # 2. Non-retryable: HTTP 404, HTTP 403, refused URL (ToolchainMiss) -> 1 request / 0 retries
        for label, path, needle in (
            ("get_404_no_retry", "/get-404", "HTTP 404"),
            ("get_403_no_retry", "/get-403", "HTTP 403"),
        ):
            try:
                sp.http_get(base + path, time.monotonic() + 3.0, 4096,
                            max_attempts=3, retry_delays=(0.05, 0.05))
                err = ""
            except sp.ToolchainMiss as e:
                err = e.reason
            check(f"http_retry.{label}", needle in err and counts.get("GET " + path) == 1,
                  (err, counts.get("GET " + path)))

        try:
            sp.http_get("http://198.51.100.1/not-allowed", time.monotonic() + 3.0, 4096,
                        max_attempts=3, retry_delays=(0.05, 0.05))
            bad_url_ok = False
        except sp.ToolchainMiss:
            bad_url_ok = True
        check("http_retry.bad_url_no_retry", bad_url_ok, bad_url_ok)

        # 3. Persistent HTTP 500 -> exact max_attempts requests then ToolchainMiss
        try:
            sp.http_get(base + "/always-500", time.monotonic() + 3.0, 4096,
                        max_attempts=3, retry_delays=(0.02, 0.02))
            e500 = ""
        except sp.ToolchainMiss as e:
            e500 = e.reason
        check("http_retry.get_500_bounded",
              "HTTP 500" in e500 and counts.get("GET /always-500") == 3,
              (e500, counts.get("GET /always-500")))

        # 4. Deadline expires -> stops without sleeping past deadline
        t_dl = time.monotonic()
        try:
            sp.http_get(base + "/deadline-503", t_dl + 0.25, 4096,
                        max_attempts=3, retry_delays=(5.0, 5.0))
            dl_err = ""
        except sp.ToolchainMiss as e:
            dl_err = e.reason
        dl_elapsed = time.monotonic() - t_dl
        check("http_retry.get_respects_deadline",
              "HTTP 503" in dl_err and dl_elapsed < 1.5 and counts.get("GET /deadline-503") == 1,
              (dl_err, round(dl_elapsed, 3), counts.get("GET /deadline-503")))

        # 5. http_head: transient 503 retries and succeeds; 404 requests once
        st_ok = sp.http_head(base + "/head-503-then-ok", 3.0, max_attempts=3, retry_delays=(0.02, 0.05))
        check("http_retry.head_503_then_ok",
              st_ok == 200 and counts.get("HEAD /head-503-then-ok") == 2,
              (st_ok, counts.get("HEAD /head-503-then-ok")))
        try:
            sp.http_head(base + "/head-404", 3.0, max_attempts=3, retry_delays=(0.05, 0.05))
            h404 = 0
        except urllib.error.HTTPError as e:
            h404 = e.code
            e.close()
        check("http_retry.head_404_no_retry",
              h404 == 404 and counts.get("HEAD /head-404") == 1,
              (h404, counts.get("HEAD /head-404")))
    finally:
        srv.shutdown()
        srv.server_close()


start_deadline()
with tempfile.TemporaryDirectory(prefix="setup-pion-ci-test-") as tmp:
    ws = os.path.join(tmp, "ws")
    write(os.path.join(ws, "pion.lock"), b"lock-v1\n")
    write(os.path.join(ws, "pkgs", "a", "pion.lock"), b"lock-a\n")
    old_pionc = mock_pionc(os.path.join(tmp, "tc", "bin"))
    rt = os.path.join(tmp, "tc", "lib", "libpionrt.a")
    write(rt, b"rt-v1")
    empty_path = os.path.join(tmp, "empty-path")
    os.makedirs(empty_path)

    # PION_SETUP_TEST_ONLY=host (verify-all.sh on macOS): only what depends on the host: a real
    # pionc built for it, and on Windows the unzip shim its runners install. Sections 1-12 are
    # environment-simulated logic: Linux runs them; Windows still runs them all
    # (test-windows.sh), since they execute on its Python and filesystem.
    if ONLY == "host":
        if WIN:
            shim_section(tmp, ws, old_pionc, empty_path)
        real_pionc_section(tmp)
        finish()
    t_sections = time.time()
    sec_tasks = logic_sections(tmp, ws, old_pionc, rt, empty_path)
    parallel(
        *sec_tasks,
        lambda: shim_section(tmp, ws, old_pionc, empty_path),
        lambda: real_pionc_section(tmp),
        width=4,
    )
    print(f"[TIME] sections 1-14 (parallel): {time.time() - t_sections:.1f}s")

    # 15. Per-commit prebuilt toolchains: publish, fetch, status (pure Python, no real pionc: the
    # E2E runs with PION_TEST_REAL_PIONC skip it; the lint step and the Windows E2E run it)
    if os.environ.get("PION_SETUP_TEST_SKIP", "") != "toolchain":
        http_retry_tests(tmp)
        toolchain_tests(tmp)

finish()
PYEOF
