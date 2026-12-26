# Loopback TLS test listeners shared by run_e2e.sh and run_verify_e2e.sh
# (each copies this file next to its server.py).
#
# The clients dial "localhost". Windows resolves it to ::1 first, and a
# refused loopback connect costs about 2 s there (SYN retries after the RST)
# before the client falls back to 127.0.0.1, on every connection. So on
# Windows a listener binds both loopback addresses, ::1 and 127.0.0.1, on one
# port; elsewhere it binds 127.0.0.1 only, as before. Never a wildcard address.
import select
import socket
import sys


class LoopbackListener:
    def __init__(self, socks):
        self.socks = socks
        self.timeout = None

    def setsockopt(self, *args):
        for s in self.socks:
            s.setsockopt(*args)

    def settimeout(self, t):
        self.timeout = t

    def getsockname(self):
        return self.socks[0].getsockname()

    def accept(self):
        ready, _, _ = select.select(self.socks, [], [], self.timeout)
        if not ready:
            raise socket.timeout("timed out")
        c, a = ready[0].accept()
        c.setblocking(True)
        return c, a

    def close(self):
        for s in self.socks:
            try:
                s.close()
            except OSError:
                pass


def _bound(fam, addr, port, opts):
    s = socket.socket(fam, socket.SOCK_STREAM)
    try:
        for o in opts:
            s.setsockopt(*o)
        if fam == socket.AF_INET6:
            s.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
        s.bind((addr, port))
        return s
    except OSError:
        s.close()
        raise


def loopback_listener(backlog=8, opts=(), addr="127.0.0.1"):
    """A listening LoopbackListener on <addr> (default 127.0.0.1), plus ::1 on
    the same port on Windows when <addr> is 127.0.0.1. <opts> are setsockopt
    argument tuples applied before bind."""
    if addr != "127.0.0.1" or sys.platform != "win32" or not socket.has_ipv6:
        fam = socket.AF_INET6 if ":" in addr else socket.AF_INET
        s = _bound(fam, addr, 0, opts)
        s.listen(backlog)
        return LoopbackListener([s])
    for _ in range(20):
        v4 = _bound(socket.AF_INET, "127.0.0.1", 0, opts)
        try:
            v6 = _bound(socket.AF_INET6, "::1", v4.getsockname()[1], opts)
        except OSError:
            # Port taken on ::1 (try another one) or no IPv6 loopback.
            v4.close()
            continue
        v4.listen(backlog)
        v6.listen(backlog)
        return LoopbackListener([v4, v6])
    # No IPv6 loopback: 127.0.0.1 alone, as on the other hosts.
    s = _bound(socket.AF_INET, "127.0.0.1", 0, opts)
    s.listen(backlog)
    return LoopbackListener([s])
