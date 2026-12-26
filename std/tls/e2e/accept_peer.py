"""Slow and silent clients of a server whose 4 threads share one listener
(serve/main.pion): accept_peer.py <server> <cert.pem> <key.pem>

A client that says nothing, or a byte now and then, may hold its thread for 10 s
in the handshake and for 3 s in the request, both counted from the start. The
cases run side by side, so all of it takes about 13 s. What counts is the order
of events; the times are only checked against limits far from the expected ones.
"""
import os, resource, socket, ssl, subprocess, sys, tempfile, threading, time

exe, cert, key = sys.argv[1:]
HANDSHAKE, REQUEST, SLACK = 10, 3, 8
ctx = ssl.create_default_context(cafile=cert)
# Open files are not to be what stops a server without a limit of its own.
soft, hard = resource.getrlimit(resource.RLIMIT_NOFILE)
resource.setrlimit(resource.RLIMIT_NOFILE, (4096 if hard == resource.RLIM_INFINITY else min(4096, hard), hard))
logs = {}  # what the server of a case says on stderr


class Server:
    def __init__(self, mode="tls"):
        self.plain = mode == "plain"
        cmd = [exe, mode] + ([] if self.plain else [cert, key])
        self.log = tempfile.TemporaryFile("w+")
        logs[threading.current_thread()] = self.log
        self.child = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=self.log, text=True)
        self.port = int(self.child.stdout.readline())

    def connect(self):
        return socket.create_connection(("127.0.0.1", self.port), timeout=60)

    def session(self):
        s = self.connect()
        return s if self.plain else ctx.wrap_socket(s, server_hostname="localhost")

    def get(self, path="/ok"):
        with self.session() as s:
            s.sendall(b"GET %s HTTP/1.1\r\nHost: localhost\r\n\r\n" % path.encode())
            answer = b""
            while True:
                part = s.recv(4096)
                if not part:
                    break
                answer += part
        if not answer.endswith(path.encode()):
            sys.exit("wrong answer: %r" % answer)

    def close(self):
        """The time from the request to close until the process ended."""
        if self.plain:
            self.child.kill()
            self.child.wait()
            return 0
        t0 = time.monotonic()
        said = self.child.communicate("\n", timeout=60)[0]
        if self.child.returncode or said != "closed\n":
            raise AssertionError("the server ended with %s, said %r" % (self.child.returncode, said))
        return time.monotonic() - t0


def first_flight():
    """What a client sends first."""
    out = ssl.MemoryBIO()
    try:
        ctx.wrap_bio(ssl.MemoryBIO(), out, server_hostname="localhost").do_handshake()
    except ssl.SSLWantReadError:
        return out.read()


def is_open(s):
    """Reads what has arrived: with TLS 1.3 that may be session tickets only."""
    s.settimeout(0)
    try:
        while s.recv(4096):
            pass
        return False
    except (BlockingIOError, ssl.SSLWantReadError):
        return True
    except OSError:
        return False
    finally:
        s.settimeout(60)


def until_cut(slow, limit, what):
    """`slow`: (socket, bytes to send one per second). Each has to be cut off, by
    the limit and not before."""
    t0, times = time.monotonic(), {}
    while len(times) < len(slow):
        now = time.monotonic() - t0
        if now > limit + SLACK:
            raise AssertionError("%s: %d of %d still open after %.1f s" % (what, len(slow) - len(times), len(slow), now))
        for i, (s, rest) in enumerate(slow):
            if i in times:
                continue
            if not is_open(s):
                times[i] = now
            elif rest:
                try:
                    s.sendall(rest.pop(0))
                except OSError:
                    times[i] = now
        time.sleep(1)
    # The threads took them a moment before `t0`, and one round is 1 s.
    if min(times.values()) < limit - 2:
        raise AssertionError("%s: cut after %.1f s" % (what, min(times.values())))
    return max(times.values())


def drip(data):
    return [bytes([b]) for b in data[:60]]


def handshakes():
    """3 of 4 threads wait for a handshake: the 4th serves everyone else."""
    srv, hello = Server(), first_flight()
    slow = [(srv.connect(), []), (srv.connect(), []), (srv.connect(), drip(hello))]
    slow[1][0].sendall(hello[: len(hello) // 2])
    for _ in range(20):
        srv.get()
    if not all(is_open(s) for s, _ in slow):
        raise AssertionError("the silent clients were gone before the others had their answers")
    took = until_cut(slow, HANDSHAKE, "handshake")
    for _ in range(20):
        srv.get()
    srv.close()
    return "20 requests beside 3 silent clients, which were cut after %.1f s" % took


def all_busy():
    """Every thread waits for a handshake: the server is back after the limit."""
    srv = Server()
    slow = [srv.connect() for _ in range(4)]
    t0 = time.monotonic()
    srv.get()
    took = time.monotonic() - t0
    if not HANDSHAKE - 2 < took < HANDSHAKE + SLACK:
        raise AssertionError("answered after %.1f s" % took)
    for s in slow:
        s.close()
    srv.close()
    return "answered after %.1f s with 4 silent clients" % took


def requests(mode):
    """The same with the request, whose limit the program sets."""
    srv = Server(mode)
    head = b"GET /slow HTTP/1.1\r\nHost: localhost\r\n" + b"X: y\r\n" * 20
    slow = [(srv.session(), []), (srv.session(), []), (srv.session(), drip(head))]
    slow[1][0].sendall(head)
    for _ in range(10):
        srv.get()
    took = until_cut(slow, REQUEST, "request")
    srv.get()
    srv.close()
    return "3 slow requests were cut after %.1f s" % took


def closing():
    """2 threads in a handshake, 2 waiting for a connection: a close from another
    thread brings all of them back, long before the handshakes are over."""
    srv = Server()
    slow = [srv.connect(), srv.connect()]
    srv.get()  # connections are taken in order, so both are in their handshake
    took = srv.close()
    if took > HANDSHAKE / 2:
        raise AssertionError("closing took %.1f s" % took)
    for s in slow:
        s.close()
    return "closed in %.0f ms" % (took * 1000)


def queue():
    """Nobody accepts: only so many connections stay open. The system takes no more
    (Linux), or resets them, some after they were connected (macOS). When the
    clients leave, the server goes on."""
    srv, socks, most, taken = Server(), [], 450, 300
    last = time.monotonic()
    while len(socks) < most and time.monotonic() - last < 2:
        try:
            socks.append(socket.create_connection(("127.0.0.1", srv.port), timeout=2))
            last = time.monotonic()
        except OSError:
            time.sleep(0.05)
    t0 = time.monotonic()
    while sum(map(is_open, socks)) > taken:
        if time.monotonic() - t0 > SLACK:
            raise AssertionError("%d of %d connections stay open" % (sum(map(is_open, socks)), len(socks)))
        time.sleep(0.1)
    count = sum(map(is_open, socks))
    for s in socks:
        s.close()
    # Until the threads have been through the closed ones, the system refuses.
    t0, refused = time.monotonic(), 0
    while True:
        try:
            srv.get()
            break
        except OSError:
            refused += 1
            if time.monotonic() - t0 > HANDSHAKE:
                raise
            time.sleep(0.1)
    took = time.monotonic() - t0
    srv.close()
    return "%d of %d connections stayed open; back after %.1f s, %d refused" % (count, len(socks), took, refused)


def no_descriptors():
    """`accept` takes its descriptor before it waits. With 2 left, 2 of the 4 threads
    fail in it: they neither spin nor end, and serve once there are more."""
    srv = Server()
    pid = srv.child.pid
    cpu = lambda: sum(map(int, open("/proc/%d/stat" % pid).read().rsplit(")", 1)[1].split()[11:13])) / os.sysconf("SC_CLK_TCK")
    limit = max(map(int, os.listdir("/proc/%d/fd" % pid))) + 3
    was = resource.prlimit(pid, resource.RLIMIT_NOFILE)
    resource.prlimit(pid, resource.RLIMIT_NOFILE, (limit, was[1]))
    # Brings each thread back to `accept`: before, it had its descriptor already.
    for s in [srv.connect() for _ in range(4)]:
        s.close()
    t0 = time.monotonic()
    while os.pread(srv.log.fileno(), 65536, 0).count(b"refused: TLS") < 4:
        if time.monotonic() - t0 > SLACK:
            raise AssertionError("the threads did not come back")
        time.sleep(0.05)
    before = cpu()
    time.sleep(2)
    used = cpu() - before
    if used > 0.5:
        raise AssertionError("%.2f s of CPU in 2 s" % used)
    resource.prlimit(pid, resource.RLIMIT_NOFILE, was)
    slow = [srv.connect() for _ in range(3)]
    t0 = time.monotonic()
    srv.get()
    took = time.monotonic() - t0
    if took > HANDSHAKE / 2:
        raise AssertionError("answered after %.1f s" % took)
    for s in slow:
        s.close()
    srv.close()
    return "%.2f s of CPU in 2 s; answered after %.1f s" % (used, took)


failed = []
def case(name, f, *args):
    try:
        print("std/tls accept, %s: %s" % (name, f(*args)), flush=True)
    except BaseException as e:
        failed.append(name)
        log = logs[threading.current_thread()]
        log.seek(0)
        print("FAIL: std/tls accept, %s: %s: %s; the server said:\n%s" % (name, type(e).__name__, e, log.read()[-3000:]), flush=True)

cases = [("handshakes", handshakes), ("all threads busy", all_busy), ("TLS requests", requests, "tls"),
         ("plain requests", requests, "plain"), ("close", closing), ("queue", queue)]
if sys.platform == "linux":
    cases.append(("no descriptors left", no_descriptors))
threads = [threading.Thread(target=case, args=c, daemon=True) for c in cases]
t0 = time.monotonic()
for t in threads:
    t.start()
for t in threads:
    t.join(max(0, t0 + 60 - time.monotonic()))
stuck = [c[0] for c, t in zip(cases, threads) if t.is_alive()]
if stuck:
    print("FAIL: std/tls accept: not done after 60 s: %s" % ", ".join(stuck), flush=True)
os._exit(1 if failed or stuck else 0)
