"""Check the running image's identity without CodeView or an ELF build ID."""
import hashlib
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile


def image_id(path, data, mtime):
    path.write_bytes(data)
    path.chmod(0o755)
    os.utime(path, (mtime, mtime))
    actual = subprocess.check_output([str(path), "--image-id"]).rstrip(b"\r\n")
    expected = prefix + hashlib.sha256(data).hexdigest().encode()
    if actual != expected:
        raise SystemExit(f"{path}: expected {expected!r}, got {actual!r}")
    return actual


image = bytearray(Path(sys.argv[1]).read_bytes())
if image.startswith(b"MZ"):
    # Hide the debug directory in both copies even if the linker emitted RSDS.
    pe, = struct.unpack_from("<I", image, 0x3c)
    opt = pe + 24
    if image[pe:pe + 4] != b"PE\0\0" or image[opt:opt + 2] != b"\x0b\x02":
        raise SystemExit("expected a PE32+ test binary")
    struct.pack_into("<II", image, opt + 112 + 6 * 8, 0, 0)
    stamp, = struct.unpack_from("<I", image, pe + 8)
    size, checksum = struct.unpack_from("<I4xI", image, opt + 56)
    prefix = f"pe-img:{stamp:08x}:{size:08x}:{checksum:08x}:sha256:".encode()
else:
    # test_rt_reap_linux is linked with --build-id=none.
    prefix = b"proc-exe:sha256:"

with tempfile.TemporaryDirectory() as tmp:
    a, b = Path(tmp) / "a.exe", Path(tmp) / "b.exe"
    # A trailing byte outside all loaded segments lets us change content at
    # constant file size, header fields, path and mtime.
    image.append(0)
    first = image_id(a, image, 1600000000)
    second = image_id(b, image, 1700000000)
    if a.stat().st_mtime == b.stat().st_mtime or first != second:
        raise SystemExit("expected identical IDs at distinct mtimes")
    image[-1] = 1
    if image_id(b, image, 1700000000) == second:
        raise SystemExit("image ID ignored a one-byte change")
    print("[PASS] image ID ignores mtime and tracks executable bytes")
