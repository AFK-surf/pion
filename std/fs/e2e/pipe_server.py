"""std/fs e2e step 14 (Windows): the named-pipe client of docs/cli-guide.md
against a real named pipe server (ctypes + kernel32 CreateNamedPipeW).

    python3 pipe_server.py <fs_e2e.exe as a Windows path>

Runs `fs_e2e.exe pipe-notify <pipe> <line>` three ways and checks what the
server received and what the client printed:
  a. a free pipe: the line arrives, byte for byte; the server can only
     identify the client (impersonation level SecurityIdentification, from
     the SQOS flags std/fs sets for pipes), while a control client opened
     without them (this script's) can be impersonated;
  b. no such pipe: NotFound (ERROR_FILE_NOT_FOUND);
  c. a single-instance pipe held by another client: ResourceBusy
     (ERROR_PIPE_BUSY) first, then, once the instance is free again, the line
     arrives after a bounded retry;
  d. the client names the pipe in its verbatim spelling, `\\?\pipe\<name>`:
     as a, identification only (std/fs recognises that spelling as a pipe);
  e. the client names it through this machine as a server,
     `\\localhost\pipe\<name>` (SMB): as a, or SKIPPED when the machine
     has no SMB client or server to reach itself with.
Every failure prints expected / actual, the error kind and the Win32 code.
"""
import ctypes
import ctypes.wintypes as wt
import os
import subprocess
import sys
import threading

k32 = ctypes.WinDLL("kernel32", use_last_error=True)
adv = ctypes.WinDLL("advapi32", use_last_error=True)
HANDLE = wt.HANDLE
INVALID = HANDLE(-1).value

k32.CreateNamedPipeW.restype = HANDLE
k32.CreateNamedPipeW.argtypes = [wt.LPCWSTR, wt.DWORD, wt.DWORD, wt.DWORD, wt.DWORD, wt.DWORD, wt.DWORD, ctypes.c_void_p]
k32.ConnectNamedPipe.argtypes = [HANDLE, ctypes.c_void_p]
k32.DisconnectNamedPipe.argtypes = [HANDLE]
k32.ReadFile.argtypes = [HANDLE, ctypes.c_void_p, wt.DWORD, ctypes.POINTER(wt.DWORD), ctypes.c_void_p]
k32.WriteFile.argtypes = [HANDLE, ctypes.c_void_p, wt.DWORD, ctypes.POINTER(wt.DWORD), ctypes.c_void_p]
k32.CloseHandle.argtypes = [HANDLE]
k32.CreateFileW.restype = HANDLE
k32.CreateFileW.argtypes = [wt.LPCWSTR, wt.DWORD, wt.DWORD, ctypes.c_void_p, wt.DWORD, wt.DWORD, HANDLE]
k32.GetCurrentThread.restype = HANDLE
adv.ImpersonateNamedPipeClient.argtypes = [HANDLE]
adv.RevertToSelf.argtypes = []
adv.OpenThreadToken.argtypes = [HANDLE, wt.DWORD, wt.BOOL, ctypes.POINTER(HANDLE)]
adv.GetTokenInformation.argtypes = [HANDLE, ctypes.c_int, ctypes.c_void_p, wt.DWORD, ctypes.POINTER(wt.DWORD)]

PIPE_ACCESS_INBOUND = 1
ERROR_BROKEN_PIPE = 109
ERROR_PIPE_CONNECTED = 535
ERROR_BAD_IMPERSONATION_LEVEL = 1346
GENERIC_WRITE = 0x40000000
OPEN_EXISTING = 3
TOKEN_QUERY = 8
TOKEN_IMPERSONATION_LEVEL = 9
LEVELS = {0: "SecurityAnonymous", 1: "SecurityIdentification", 2: "SecurityImpersonation", 3: "SecurityDelegation"}

# The console / pipe encoding on Windows is often not UTF-8: never let a
# report with a non-ASCII character (the test line has one) fail to print.
sys.stdout.reconfigure(encoding="utf-8", errors="backslashreplace")
sys.stderr.reconfigure(encoding="utf-8", errors="backslashreplace")

APP = sys.argv[1]
TAG = "pion-fs-e2e-%d" % os.getpid()
failures = []


def fail(what, want, got):
    failures.append("%s\n  want: %s\n  got:  %s" % (what, want, got))


def make_pipe(name):
    h = k32.CreateNamedPipeW(name, PIPE_ACCESS_INBOUND, 0, 1, 0, 4096, 0, None)
    if h == INVALID:
        raise SystemExit("FAIL: CreateNamedPipeW(%s): Win32 error %d" % (name, ctypes.get_last_error()))
    return h


def connect(h):
    if not k32.ConnectNamedPipe(h, None) and ctypes.get_last_error() != ERROR_PIPE_CONNECTED:
        return "ConnectNamedPipe: Win32 error %d" % ctypes.get_last_error()
    return None


def read_all(h, limit=None):
    """Reads until the client closes (or `limit` bytes); (bytes, error text or None)."""
    out = b""
    buf = ctypes.create_string_buffer(4096)
    got = wt.DWORD(0)
    while limit is None or len(out) < limit:
        if not k32.ReadFile(h, buf, 4096 if limit is None else limit - len(out), ctypes.byref(got), None):
            e = ctypes.get_last_error()
            return out, (None if e == ERROR_BROKEN_PIPE else "ReadFile: Win32 error %d" % e)
        out += buf.raw[: got.value]
    return out, None


def client_level(h):
    """Impersonation level the server gets for the connected client (call
    after reading from it): a name from LEVELS, or why it could not be read."""
    if not adv.ImpersonateNamedPipeClient(h):
        return "ImpersonateNamedPipeClient: Win32 error %d" % ctypes.get_last_error()
    try:
        tok = HANDLE()
        if not adv.OpenThreadToken(k32.GetCurrentThread(), TOKEN_QUERY, True, ctypes.byref(tok)):
            e = ctypes.get_last_error()
            # An identification-level token may be refused outright: that is
            # still "cannot act as the client".
            return "SecurityIdentification" if e == ERROR_BAD_IMPERSONATION_LEVEL else "OpenThreadToken: Win32 error %d" % e
        lvl = wt.DWORD(0)
        n = wt.DWORD(0)
        ok = adv.GetTokenInformation(tok, TOKEN_IMPERSONATION_LEVEL, ctypes.byref(lvl), 4, ctypes.byref(n))
        e = ctypes.get_last_error()
        k32.CloseHandle(tok)
        return LEVELS.get(lvl.value, str(lvl.value)) if ok else "GetTokenInformation: Win32 error %d" % e
    finally:
        adv.RevertToSelf()


def run_client(name, line):
    return subprocess.Popen([APP, "pipe-notify", name, line], stdout=subprocess.PIPE, stderr=subprocess.PIPE)


def finish(p, what):
    try:
        out, err = p.communicate(timeout=30)
    except subprocess.TimeoutExpired:
        p.kill()
        out, err = p.communicate()
        fail(what + ": client did not finish in 30 s", "exit", "killed; stdout %r stderr %r" % (out, err))
    return out.decode("utf-8", "replace").replace("\r", "").strip(), p.returncode, err.decode("utf-8", "replace").strip()


# SMB unavailable: the network path, name or service cannot be reached.
SMB_UNAVAILABLE = {51, 53, 59, 64, 67, 1219, 1231, 1232, 1311}


def free_pipe(case, client_spelling, skip_codes=()):
    """A free pipe the server names `\\.\pipe\...`, the client names with
    `client_spelling(name)`: the line arrives byte for byte and the server can
    only identify the client. Returns None, or the Win32 code of a client
    error in `skip_codes` (the case is then skipped)."""
    pipe = "%s-%s" % (TAG, case[0])
    h = make_pipe("\\\\.\\pipe\\" + pipe)
    res = {}

    def serve():
        e = connect(h)
        if e:
            res["err"] = e
            return
        # One byte first: the client is still connected (its FlushFileBuffers
        # waits until everything is read), so it can be impersonated now.
        first, e = read_all(h, 1)
        res["level"] = client_level(h) if not e else "not read: " + e
        rest, e2 = read_all(h)
        res["data"], res["err"] = first + rest, e or e2

    t = threading.Thread(target=serve, daemon=True)
    t.start()
    out, code, err = finish(run_client(client_spelling(pipe), "hello pipe ✓"), case)
    if code == 1 and skip_codes:
        for c in skip_codes:
            if (" code=%d " % c) in out:
                return c  # the server thread stays in ConnectNamedPipe: os._exit ends it
    t.join(10)
    if t.is_alive():
        fail(case + ": server", "the client connects within 10 s", "still waiting in ConnectNamedPipe")
    else:
        k32.CloseHandle(h)
    if (out, code) != ("pipe ok retries=0", 0):
        fail(case + ": client", "exit 0, 'pipe ok retries=0'", "exit %s, %r, stderr %r" % (code, out, err))
    if res.get("err"):
        fail(case + ": server", "no error", res["err"])
    if res.get("data") != "hello pipe ✓\n".encode("utf-8"):
        fail(case + ": bytes received", repr("hello pipe ✓\n".encode("utf-8")), repr(res.get("data")))
    if res.get("level") != "SecurityIdentification":
        fail(case + ": impersonation level of the std/fs client (SQOS)", "SecurityIdentification", res.get("level"))
    return None


# a. A free pipe.
free_pipe("a. free pipe", lambda n: "\\\\.\\pipe\\" + n)

# b. No such pipe.
out, code, err = finish(run_client("\\\\.\\pipe\\%s-missing" % TAG, "x"), "b. missing pipe")
if code != 1 or not out.startswith("pipe error: not_found code=2 retries=0"):
    fail("b. missing pipe", "exit 1, 'pipe error: not_found code=2 retries=0 (...)'", "exit %s, %r, stderr %r" % (code, out, err))

# c. A single-instance pipe another client holds.
name = "\\\\.\\pipe\\%s-c" % TAG
h = make_pipe(name)
holder = k32.CreateFileW(name, GENERIC_WRITE, 0, None, OPEN_EXISTING, 0, None)
if holder == INVALID:
    raise SystemExit("FAIL: c. holder CreateFileW: Win32 error %d" % ctypes.get_last_error())
e = connect(h)
if e:
    raise SystemExit("FAIL: c. connect holder: " + e)
n = wt.DWORD(0)
k32.WriteFile(holder, b"h", 1, ctypes.byref(n), None)
first, e = read_all(h, 1)
control = client_level(h)
if control != "SecurityImpersonation":
    fail("c. control: impersonation level of a client opened without SQOS flags", "SecurityImpersonation", control)
p = run_client(name, "after busy")
# Its first line, read with a deadline (a thread: pipes cannot be selected
# on Windows), so a client that never answers fails the case, not the job.
first_line = []
reader = threading.Thread(target=lambda: first_line.append(p.stdout.readline()), daemon=True)
reader.start()
reader.join(30)
busy = first_line[0].decode("utf-8", "replace").replace("\r", "").strip() if first_line else "<no line within 30 s>"
if busy != "busy resource_busy code=231":
    fail("c. busy pipe: first answer", "'busy resource_busy code=231'", repr(busy))
# Free the only instance: the holder goes, the server takes the next client.
k32.CloseHandle(holder)
read_all(h)
k32.DisconnectNamedPipe(h)
res = {}


def serve_c():
    e = connect(h)
    if e:
        res["err"] = e
        return
    res["data"], res["err"] = read_all(h)


t = threading.Thread(target=serve_c, daemon=True)
t.start()
out, code, err = finish(p, "c. busy pipe")
t.join(10)
if t.is_alive():
    fail("c. busy pipe: server", "the client connects again within 10 s", "still waiting in ConnectNamedPipe")
else:
    k32.CloseHandle(h)
if code != 0 or not out.startswith("pipe ok retries=") or out == "pipe ok retries=0":
    fail("c. busy pipe: client after the instance is free", "exit 0, 'pipe ok retries=<n>' with n >= 1", "exit %s, %r, stderr %r" % (code, out, err))
if res.get("err"):
    fail("c. busy pipe: server", "no error", res["err"])
if res.get("data") != b"after busy\n":
    fail("c. busy pipe: bytes received", repr(b"after busy\n"), repr(res.get("data")))

# d. The verbatim spelling.
free_pipe("d. verbatim spelling", lambda n: "\\\\?\\pipe\\" + n)

# e. Through this machine as a server (SMB).
smb = free_pipe("e. localhost spelling", lambda n: "\\\\localhost\\pipe\\" + n, SMB_UNAVAILABLE)
smb_note = "localhost (SMB) SKIPPED: Win32 error %d" % smb if smb else "localhost (identification only)"
if smb:
    print("SKIPPED: e. localhost spelling: no SMB path to this machine (Win32 error %d)" % smb, flush=True)

# os._exit: a server thread still blocked in ConnectNamedPipe must not keep
# the process (and the CI step) waiting.
if failures:
    print("FAIL: std/fs e2e: named pipe client:\n" + "\n".join(failures), file=sys.stderr, flush=True)
    os._exit(1)
print("named pipe ok: free (identification only), missing (not_found 2), busy (resource_busy 231, then %s), verbatim (identification only), %s" % (out, smb_note), flush=True)
os._exit(0)
