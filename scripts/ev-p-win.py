import os, socket, ssl, subprocess, sys, threading, time
exe, cert, key = sys.argv[1:]
import resource, atexit
def _ru():
    for n,w in (("server",resource.RUSAGE_SELF),("clients",resource.RUSAGE_CHILDREN)):
        u=resource.getrusage(w); print("[RU] %s user=%.2f sys=%.2f csw=%d"%(n,u.ru_utime,u.ru_stime,u.ru_nvcsw+u.ru_nivcsw),flush=True)
atexit.register(_ru)
piece = bytes((i * 31 + i // 251) % 256 for i in range(65521))
env = os.environ.copy()
env["SSL_CERT_FILE"] = cert
if sys.platform in ("msys", "cygwin"):
    env["SSL_CERT_FILE"] = subprocess.check_output(["cygpath", "-w", cert], text=True).strip()

mac = sys.platform == "darwin"
windows = sys.platform in ("msys", "cygwin", "win32")

def run(version, way, pieces, count, reads, peer="", ciphers=None, at_once=1):
    # `peer`: "unread" sends 64 KB before the client writes, "slow" takes 0.5 ms
    # to read a record, "reply" does so and answers each with a byte, and
    # "refuse" reads a little, answers, ends its side and closes with the rest
    # unread, which resets the connection.
    unread = peer == "unread"
    total = pieces * len(piece) or 16
    what = "%s %s %d bytes%s%s" % (version.name, way, total, ", " + (peer or "never reads") if peer or not reads else "", ", " + ciphers if ciphers else "") + (", %d at once" % at_once if at_once > 1 else "")
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.maximum_version = version
    if ciphers:
        ctx.set_ciphers(ciphers)
    ctx.load_cert_chain(cert, key)
    want = piece * pieces or piece[:16]
    bad = {}
    # A Windows peer that sends once the client is gone (its session tickets, if
    # it is slow) is reset and loses what it has not read. Only a client that waits
    # for the peer's end avoids that, so there it says when it has sent everything.
    told = unread or windows
    refusals = []
    srv = socket.socket()
    big = mac and reads and peer != "refuse" and pieces
    if mac and peer != "refuse" or windows and not reads:
        # A small window keeps the end of the stream with the client when it closes.
        # Windows would otherwise widen it, and take in the rest unread.
        srv.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 65536 if big else 4096)
    srv.bind(("127.0.0.1", 0))
    srv.listen(8)
    srv.settimeout(30)
    child = children[what] = subprocess.Popen([exe, "sendclose", str(srv.getsockname()[1]), way, str(pieces), str(count // at_once), "unread" if told else "refuse" if peer == "refuse" else "read", str(at_once)], env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    def serve(i, raw):
        raw.settimeout(30)
        s = None
        raw_s = raw
        got = bytearray()
        try:
            if peer == "reply":
                # OpenSSL 4 reads nothing more once a write to the socket failed,
                # although the rest is there. So it does not get the socket.
                inp, out = ssl.MemoryBIO(), ssl.MemoryBIO()
                s = ctx.wrap_bio(inp, out, server_side=True)
                def step(f, *args):
                    while True:
                        try:
                            result, done = f(*args), True
                        except ssl.SSLWantReadError:
                            done = False
                        try:
                            raw.sendall(out.read())
                        except OSError:  # the client is gone; what it sent is still read
                            pass
                        if done:
                            return result
                        b = raw.recv(65536)
                        inp.write(b) if b else inp.write_eof()
                step(s.do_handshake)
            else:
                s = raw_s = ctx.wrap_socket(raw, server_side=True, suppress_ragged_eofs=False)
            if s.version() != version.name.replace("_", "."):
                failed.append("%s: negotiated %s" % (what, s.version()))
            if unread:
                s.sendall(piece)
            if told:
                child.stdin.write("\n")
                child.stdin.flush()
            if not reads:
                child.wait(timeout=30)
                s.close()
                return
            if peer == "refuse":
                s.recv(1)
                s.sendall(b"no")
                s.setblocking(False)
                try:
                    s.unwrap()  # sends close_notify; the client's is not waited for
                except ssl.SSLError:
                    pass
                # The client gets the answer and its end before the reset.
                until = time.monotonic() + 5
                while s.getsockopt(socket.SOL_SOCKET, 0x1024) > 0 and time.monotonic() < until:  # SO_NWRITE
                    time.sleep(0.0005)
                s.close()
                return
            while True:
                b = step(s.read, 65536) if peer == "reply" else s.recv(65536)
                if not b:
                    break
                got += b
                if big and len(got) - len(b) < total - 262144 <= len(got):
                    raw_s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)
                if peer in ("slow", "reply"):
                    time.sleep(0.0005)
                if peer == "reply":
                    step(s.write, b"k")
            end = "end"
        except OSError as e:
            end = str(e)
            if peer == "refuse":  # the client's end of it is what counts
                refusals.append(end)
                raw.close()
                return
        # Closing with data unread may reset the connection right after the
        # last byte: the end is then lost, but nothing before it.
        if reads and (got != want or end != "end" and peer not in ("unread", "reply")):
            bad[i] = ("%d of %d bytes%s, %s" % (len(got), total, "" if want.startswith(got) else " (wrong)", end))
        raw.close()
        if s and reads and peer != "reply":
            s.close()
    peers = []
    try:
        for i in range(count):
            raw = srv.accept()[0]
            if at_once == 1:
                serve(i, raw)
                if peer == "refuse":  # the reset is there
                    child.stdin.write("\n")
                    child.stdin.flush()
            else:
                peers.append(threading.Thread(target=serve, args=(i, raw)))
                peers[-1].start()
        for t in peers:
            t.join()
        out = child.communicate(timeout=30)[0].strip()
    finally:
        srv.close()
        if child.poll() is None:
            child.kill()
            print("std/tls sendclose %s: gave up on the client, which said: %s" % (what, child.communicate()[0].strip()), flush=True)
    if not reads and out.endswith("limit: 0"):
        waited.add(way)
    late = [int(i) for line in out.splitlines() for i in line.rpartition("limit:")[2].split()] if child.returncode == 0 else []
    if mac and reads:  # with 5 s, a busy machine is no excuse
        bad.update((i, bad.get(i, "every byte, but the close") + " waited until the limit") for i in late)
    elif at_once == 1:
        for i in late:
            bad.pop(i, None)
    else:  # the order of the connections says nothing here, so only the number counts
        for i in list(bad)[:len(late)]:
            bad.pop(i)
    ok = not bad and child.returncode == 0
    lines.append("std/tls sendclose %s: %s%s%s" % (what, "ok" if ok else "FAIL", " %d of %d cut short, first: %s" % (len(bad), count, next(iter(bad.values()))) if bad else "", (", %d refusals went wrong, first: %s" % (len(refusals), refusals[0]) if refusals else "") + "; " + out.replace("\n", " | ")))
    failed.extend([] if ok else [what])

lines, failed, waited, children = [], [], set(), {}
work = []
# Only macOS connects by itself; elsewhere both ways are one.
ways = ("native", "wrap") if mac else ("wrap",)
versions = [ssl.TLSVersion.TLSv1_3] * ssl.HAS_TLSv1_3 + [ssl.TLSVersion.TLSv1_2]
newest = versions[0]
for version in versions:
    for way in ways:
        work += [(version, way, 0, 40, True), (version, way, 16, 40, True)]
# What the peer sent and nobody read must not cost it the end of the stream.
# (With TLS 1.3 its session tickets are unread in the groups above, too.)
work += [(newest, way, n, 40, True, "unread") for way in ways for n in (0, 16)]
if mac:
    # These closes take 50 to 150 ms, far from the limit. Side by side they leave
    # more often a moment in which TCP has nothing to send while the last records
    # are still above it; the peer's bytes keep coming in as the socket goes away;
    # and the records of a CBC suite do not tell how many bytes they hold.
    work += [(newest, "wrap", 16, 160, True, "slow", None, 8)]
    work += [(newest, way, 16, 40, True, "reply", None, 8) for way in ("native", "wrap")]
    # The client reads the answer to its end and closes once it is told that the
    # reset came, with part of what it wrote not acknowledged.
    work += [(version, "wrap", 4, 6, True, "refuse") for version in versions for _ in range(4)]
    work += [(ssl.TLSVersion.TLSv1_2, way, 16, 80, True, "slow", "ECDHE-ECDSA-AES128-SHA", 8) for way in ("native", "wrap")]
else:
    # No "reply" on Windows: a peer there that sends once the client is gone loses
    # what it received and has not read, whatever the client's close waited for.
    work += [(newest, "wrap", 16, 10, True, peer) for peer in (("slow",) if windows else ("slow", "reply"))]
# How much a peer that never reads takes before a write blocks depends on the
# system. The most that still fits leaves the close something to wait for, so
# one of these sizes reaches the limit.
fill = range(3, 11) if mac else (1, 2, 4, 16, 64)
for way in ways:
    work += [(newest, way, n, 1, False) for n in fill]
def guarded(job):
    try:
        run(*job)
    except BaseException as e:
        failed.append("%s: %r" % (job, e))
threads = [threading.Thread(target=guarded, args=(job,), daemon=True) for job in work]
t0 = time.monotonic()
for t in threads:
    t.start()
for t in threads:
    t.join(max(0, t0 + 40 - time.monotonic()))
print("\n".join(sorted(lines)))
stuck = [what for what, child in children.items() if child.poll() is None]
if stuck or any(t.is_alive() for t in threads):
    for what in stuck:
        children[what].kill()
    print("FAIL: std/tls sendclose: not done after 40 s: " + ("; ".join(stuck) or "peer"), flush=True)
    os._exit(1)
failed += ["%s: no close waited for a peer that never reads" % w for w in ways if w not in waited]
if failed:
    sys.exit("FAIL: std/tls sendclose: " + "; ".join(failed))
for version in versions:  # `serve` checked what each connection negotiated
    names = dict.fromkeys("%s %s" % (way, peer[0] if peer else "%d pieces" % n if reads else "never reads") for v, way, n, _, reads, *peer in work if v == version)
    print("[SUMMARY] std/tls sendclose ok, negotiated %s: %s" % (version.name.replace("_", "."), "; ".join(names)))
print("std/tls sendclose: %d connections, %.2f s" % (sum(j[3] for j in work), time.monotonic() - t0))
