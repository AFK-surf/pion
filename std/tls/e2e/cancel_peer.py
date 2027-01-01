"""Hold each peer open until the cancellable client returns."""
import socket
import ssl
import subprocess
import sys

client, cert, key = sys.argv[1:]
context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain(cert, key)
modes = ["wrap"]
if sys.platform == "darwin":
    modes.append("native")
modes.extend(("text", "bytes"))

for mode in modes:
    with socket.socket() as listener:
        listener.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 16384)
        listener.settimeout(10)
        listener.bind(("127.0.0.1", 0))
        listener.listen()
        port = listener.getsockname()[1]
        with subprocess.Popen([client, "cancel", str(port), mode],
                              stdin=subprocess.PIPE) as proc:
            try:
                raw, _ = listener.accept()
                with raw:
                    raw.settimeout(10)
                    if mode in ("wrap", "native"):
                        if not raw.recv(8192):
                            raise RuntimeError("client did not send ClientHello")
                        proc.communicate(b"cancel\n", timeout=8)
                    else:
                        with context.wrap_socket(raw, server_side=True):
                            proc.communicate(timeout=8)
                if proc.returncode != 0:
                    raise RuntimeError(f"{mode} cancellation failed")
            finally:
                if proc.poll() is None:
                    proc.kill()
    print(f"TLS cancellation: {mode} passed")
