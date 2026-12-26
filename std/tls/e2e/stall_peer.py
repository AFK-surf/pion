"""The peer of run_stall_e2e.sh (macOS): stops reading for 10.6 s while
the client still writes, then takes everything.

A peer that frees less than half of its full buffer does not tell the client.
After about 5 s the client's system sends what its last known window still takes,
and after 5 s more it probes the closed window with a single byte: that distorts
the system's byte counts. The closes that follow must not wait for bytes that
arrived: they would do so without end, so none may reach the limit, which the
client raises to 5 s (`send_close` in main.pion). A busy machine only makes them
slower. Every stream has to arrive whole.

This holds only if the close comes after the stall. The client says when a write
is done, and none may be before the peer reads again: otherwise the system had
room for all of it, and the case runs again with more.

  python3 stall_peer.py <client> <cert> <key>
"""
import fcntl, os, socket, ssl, struct, subprocess, sys, tempfile, termios, threading, time

exe, cert, key = sys.argv[1:]
piece = bytes((i * 31 + i // 251) % 256 for i in range(65521))
STALL = 10.6
COUNT, AT_ONCE = 8, 4  # the first AT_ONCE connections stall, side by side

ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain(cert, key)
VERSION = "TLSv1.3" if ssl.HAS_TLSv1_3 else "TLSv1.2"


def queued(sock):  # bytes that arrived and were not read
    return struct.unpack("i", fcntl.ioctl(sock, termios.FIONREAD, bytes(4)))[0]


def run(pieces):
    """None when the client had written everything too early."""
    want = piece * pieces
    srv = socket.socket()
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)
    srv.bind(("127.0.0.1", 0))
    srv.listen(COUNT)
    srv.settimeout(30)
    log = tempfile.TemporaryFile("w+")
    child = subprocess.Popen([exe, "sendclose", str(srv.getsockname()[1]), "native", str(pieces), str(COUNT // AT_ONCE), "tell", str(AT_ONCE)],
                             env=dict(os.environ, SSL_CERT_FILE=cert), stdout=log, stderr=subprocess.STDOUT)
    together = threading.Barrier(AT_ONCE)
    ended = [None] * COUNT
    gaps = [0.0] * COUNT
    early = []

    def said():
        return os.pread(log.fileno(), 1 << 20, 0).decode()

    def still_writing(when):  # looked at by all before any of them reads on
        together.wait(30)
        if "written" in said():
            early.append(when)
        together.wait(30)
        return not early

    def serve(i, raw):
        raw.settimeout(30)
        got = b""
        waited_for = i < AT_ONCE  # by the others, until all have looked twice
        try:
            s = ctx.wrap_socket(raw, server_side=True, suppress_ragged_eofs=False)
            if s.version() != VERSION:
                raise OSError("negotiated %s" % s.version())
            if i < AT_ONCE:
                full = -1
                while full != queued(s):  # until the client's system cannot send any more
                    full = queued(s)
                    time.sleep(0.2)
                if still_writing("as the stall began"):
                    while len(got) < full * 0.3:
                        got += s.recv(65536)
                    time.sleep(STALL)
                    still_writing("as the stall ended")
                waited_for = False
            while True:
                b = s.recv(65536)
                if not b:
                    break
                got += b
                last = time.monotonic()
            gaps[i] = time.monotonic() - last
            ended[i] = "ok" if got == want else "%d of %d bytes" % (len(got), len(want))
            s.close()
        except (OSError, threading.BrokenBarrierError) as e:
            if waited_for:
                together.abort()
            ended[i] = "%d of %d bytes, %r" % (len(got), len(want), e)

    t0 = time.monotonic()
    try:
        peers = []
        for i in range(COUNT):
            peers.append(threading.Thread(target=serve, args=(i, srv.accept()[0]), daemon=True))
            peers[-1].start()
        for t in peers:
            t.join(60)
        child.wait(timeout=30)
    finally:
        srv.close()
        if child.poll() is None:
            child.kill()
            child.wait()
        print("std/tls stall, %d bytes: %s; longest from the last byte to the end %.1f ms; %s; %.2f s" % (len(want), ended, max(gaps) * 1000, " | ".join(l for l in said().splitlines() if l != "written"), time.monotonic() - t0), flush=True)
    late = sum(len(l.partition("limit:")[2].split()) for l in said().splitlines())
    if None in ended or child.returncode or said().count("limit:") != AT_ONCE:
        sys.exit("FAIL: std/tls stall: a connection or the client failed (exit %s)" % child.returncode)
    cut = sum(e != "ok" for e in ended)
    if cut or late:
        sys.exit("FAIL: std/tls stall: %d streams cut, %d closes waited until the limit" % (cut, late))
    if early:
        print("std/tls stall: the premise does not hold: a write of %d bytes was done %s" % (len(want), early[0]), flush=True)
        return None
    longest = max(int(l.partition("longest ")[2].split()[0]) for l in said().splitlines() if "longest " in l)
    # The one line that the log of a passing run keeps.
    print("[SUMMARY] std/tls stall: %s, %d/%d ok, premise at %.0f MB, longest from the last byte to the end %.0f ms, longest close %.0f ms" % (VERSION, ended.count("ok"), COUNT, len(want) / 1e6, max(gaps) * 1000, longest / 1000), flush=True)
    return True


# 5 MB, over the 4 MB to which the system lets a send buffer grow by default.
if not any(run(pieces) for pieces in (80, 160, 320)):
    sys.exit("FAIL: std/tls stall: the premise does not hold with any size")
